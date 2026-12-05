;; Background work and long-lived handles, under one set of verbs: a
;; background cell ("cell"), a `bash` job ("bash"), a direct child ("child"),
;; a rizin session ("rz"), a worktree ("worktree"), and the family roster ("agents", listed only). Each verb
;; sends the request its kind's own function always sent and returns that
;; reply unchanged. Names starting with % are internal.

(define %job-kinds (list "cell" "bash" "child" "rz" "worktree" "agents"))

;; How an error names a kind's job (#f is `job-list` without kind:).
(define (%job-noun kind)
  (cond
    [(not kind) "every kind's list"]
    [(equal? kind "rz") "an rz session"]
    [(equal? kind "worktree") "a worktree"]
    [(equal? kind "agents") "the agents roster"]
    [else (string-append "a " kind " job")]))

;; The kind of `handle`: kind: when given; else the row's own key (a cell's
;; state has 'cell, a bash result or job 'job, a spawn handle or child row
;; 'rlm_child_id, a rizin session an integer 'session, a worktree 'repo and
;; 'path); a list is children; an integer is a rizin session's id; a bare
;; string is looked up as a background cell, then a bash job, and anything
;; else is a child's name or id (a
;; worktree's name says kind: "worktree", since a child may share it).
(define (%job-kind who handle kind)
  (cond
    [kind
     (if (member kind %job-kinds)
         kind
         (error who (string-append "kind: is one of cell, bash, child, rz, worktree,"
                               " agents, not "
                               (to-string kind))))]
    [(%object? handle)
     (cond
       [(%field-entry handle 'cell) "cell"]
       [(string? (%field handle 'job #f)) "bash"]
       [(%field-entry handle 'rlm_child_id) "child"]
       [(integer? (%field handle 'session #f)) "rz"]
       [(and (%field-entry handle 'repo) (%field-entry handle 'path)) "worktree"]
       [else (error who (string-append "the row is no job's: it has none of 'cell, 'job,"
                                   " 'rlm_child_id, 'session, 'repo"))])]
    [(list? handle) "child"]
    [(integer? handle) "rz"]
    [(string? handle)
     (let ([id (trim handle)])
       (cond
         [(member id (map (lambda (row) (%field row 'cell)) (%cell "list"))) "cell"]
         [(member id (map (lambda (row) (%field row 'job)) (%native "bash-jobs" (hash)))) "bash"]
         [else "child"]))]
    [else
     (error who (string-append "a job is a cell id, a bash job, a child (its name, id, handle"
                           " or row), a rizin session id, or a worktree's"
                           " name, or a row one of them returned"))]))

;; The id a cell or worktree handle names.
(define (%job-id who handle key)
  (cond
    [(string? handle) (trim handle)]
    [(and (%object? handle) (string? (%field handle key #f))) (%field handle key)]
    [else (error who (string-append "expected an id or a row with a '" (symbol->string key)))]))

;; Refuse an option that only one kind of job reads.
(define (%job-only who kind option value reader)
  (when (and value (not (equal? kind reader)))
    (error who (string-append option " is for " (%job-noun reader) ", not " (%job-noun kind)))))

;; Refuse a verb a kind does not answer.
(define (%job-none who kind)
  (%native-raise (string-append who ": " (%job-noun kind)
                        (if (equal? kind "agents")
                            " is read with (job-list kind: \"agents\")"
                            " has nothing to wait for"))))

;; A bash operation's reply, its refusals worded for `who`.
(define (%job-bash who operation options)
  (let ([reply (%native-call operation options)])
    (cond
      [(assq 'error reply)
       => (lambda (refusal)
            (%native-raise
             (let ([reason (cdr refusal)]
                   [prefix (string-append operation ": ")])
               (if (starts-with? reason prefix)
                   (string-append who ": " (substring reason (string-length prefix) (string-length reason)))
                   reason))))]
      [else (%bash-settled (cdr (assq 'value reply)))])))

;; A worktree operation's reply, its refusals worded for `who`.
(define (%job-worktree who operation payload)
  (let ([reply (%json-decode (%worktree-call operation (value->jsexpr-string payload)))]
        [prefix (string-append operation ": ")])
    (cond
      [(assq 'error reply)
       => (lambda (refusal)
            (let ([reason (cdr refusal)])
              (if (starts-with? reason prefix)
                  (error who (substring reason (string-length prefix) (string-length reason)))
                  (%raise-text reason))))]
      [else (%exact-integers (cdr (assq 'value reply)))])))

;; The one row of `rows` whose `key` is `id`, or the error `missing`.
(define (%job-row who rows key id missing)
  (let ([found (filter (lambda (row) (equal? (%field row key) id)) rows)])
    (if (pair? found) (car found) (error who (string-append missing)))))

;; Collected rows of children: a list of rows for a list of handles, the row
;; for one handle. `timeout-ms` 0 does not wait.
(define (%job-children who handle timeout-ms)
  (let* ([many (and (list? handle) (not (%object? handle)))]
         [rows (%field (%host-call "rlm.collect"
                                   (hash 'targets (map (lambda (target) (%child-selector who target))
                                                       (if many handle (list handle)))
                                         'timeout_ms timeout-ms))
                       'results)])
    (cond
      [many rows]
      [(pair? rows) (car rows)]
      [else (error who (string-append "no direct child is " (%child-selector who handle)))])))

;; Where a job stands, without waiting: a cell's state, a bash job's
;; standing and output (tail: lines), a child's collected row, a rizin
;; session's row, a worktree's row (with diff: #t its changes since it was made, the carried
;; changes excluded, as a patch string).
(define/kw (job-status handle kind: [kind #f] tail: [tail #f] diff: [diff #f])
  (let ([kind (%job-kind "job-status" handle kind)])
    (%job-only "job-status" kind "tail:" tail "bash")
    (%job-only "job-status" kind "diff:" diff "worktree")
    (cond
      [(equal? kind "cell") (%cell "status" (%job-id "job-status" handle 'cell))]
      [(equal? kind "bash")
       (%job-bash "job-status" "bash-output"
                  (%options (hash 'job (%bash-job "job-status" handle)) 'lines tail))]
      [(equal? kind "child") (%job-children "job-status" handle 0)]
      [(equal? kind "rz")
       (let ([id (%rz-id handle)])
         (%job-row "job-status" (%rz "job-status" "sessions" (hash)) 'session id
                   (string-append "no rizin session " (to-string id) " in this kernel")))]
      [(and (equal? kind "worktree") diff)
       (%job-worktree "job-status" "worktree-diff"
                      (hash 'target (if (string? handle) (trim handle) handle)))]
      [(equal? kind "worktree")
       (let ([name (%job-id "job-status" handle 'name)])
         (%job-row "job-status" (%job-worktree "job-status" "worktree-list" (hash)) 'name name
                   (string-append "no worktree named '" name "' in this session")))]
      [else (%job-none "job-status" kind)])))

;; Wait up to `seconds` for a job: a bash job's window by default, 10 s
;; otherwise. A cell's state, a bash job's result or snapshot, a child's row
;; (rows for a list of children, once they settle or one waits on you). A
;; rizin session, a worktree and the
;; roster have nothing to wait for. kind: "message" takes no handle: it
;; waits up to timeout-ms: (1 to 600000) for a family member's direct
;; message, sender: and sender-role: narrowing whose counts: {outcome,
;; messageId, senderName, senderRole, preview, blockedVia} with outcome
;; "message", "timeout", "cycle", or "no_sender".
;;
;; until: takes no handle either: it waits inside the turn until `check`
;; holds, {status, value, checks, waited-ms}. `check` is a procedure of no
;; arguments (it holds when it returns anything but #f, and that is the
;; value) or a shell command (it holds when it exits 0; the value is its
;; last result, so a timeout still carries what it printed). It is checked
;; at once, then every every: seconds until timeout-ms: (default 60000, at
;; most 3600000) have passed; status is "met" or "timed_out". The wait
;; prints a line when it starts, every 30 seconds, and when it ends
;; (label: names what it waits for), and the cell's yield window does not
;; run while it waits (`%cell` "hold"); a stopped cell stops it at once.
(define/kw (job-wait [handle #f] [seconds #f]
                  kind: [kind #f]
                  timeout-ms: [timeout-ms #f]
                  sender: [sender #f]
                  sender-role: [sender-role #f]
                  until: [check #f]
                  every: [every #f]
                  label: [label #f])
  (cond
    [check
     (when (or handle seconds kind sender sender-role)
       (%raise "job-wait: until: waits on its own condition: it takes no handle, seconds, kind:, sender: or sender-role:; bound it with timeout-ms:"))
     (unless (or (procedure? check) (string? check))
       (%raise "job-wait: until: is a procedure of no arguments or a shell command string"))
     (let ([timeout-ms (or timeout-ms 60000)]
           [every (or every 1)])
       (unless (and (number? timeout-ms) (> timeout-ms 0) (<= timeout-ms 3600000))
         (%raise "job-wait: timeout-ms: is more than 0 and at most 3600000 with until:"))
       (unless (and (number? every) (>= every 0.05))
         (%raise "job-wait: every: is at least 0.05 seconds"))
       (let* ([test (if (string? check)
                        (lambda ()
                          (let ([run (bash check)])
                            (cons (equal? (%field run 'exit-code) 0) run)))
                        (lambda () (let ([value (check)]) (cons value value))))]
              [what (cond [(string? label) label] [(string? check) check] [else "the condition"])]
              [timeout (let ([seconds (/ timeout-ms 1000)])
                         (if (integer? seconds) (exact seconds) (exact->inexact seconds)))]
              [start (current-inexact-milliseconds)]
              [end (+ start timeout-ms)]
              [seconds (lambda ()
                         (number->string
                          (exact (round (/ (- (current-inexact-milliseconds) start) 1000)))))])
         (displayln (string-append "waiting up to " (number->string timeout) " s for " what))
         ;; The last check may start at the timeout: a command's own wait is 10 s.
         (%cell "hold" (+ timeout 15))
         (let loop ([checks 1] [said start])
           (let* ([checked (test)]
                  [met (car checked)]
                  [now (current-inexact-milliseconds)])
             (cond
               [(or met (>= now end))
                (let ([status (if met "met" "timed_out")])
                  (%cell "release" status)
                  ;; What the wait was, never the clock's reading: a timed-out wait
                  ;; ran to its bound, a met one to its check.
                  (displayln (string-append what
                                            (if met
                                                (string-append ": met at check " (number->string checks))
                                                (string-append ": timed out after " (number->string timeout) " s"))))
                  (%object 'status status
                           'value (cdr checked)
                           'checks checks
                           'waited-ms (exact (round (- now start)))))]
               [else
                (let ([said (if (>= (- now said) 30000)
                                (begin (displayln (string-append "still waiting for " what ": "
                                                                 (seconds) " s"))
                                       now)
                                said)])
                  (time/sleep-ms (exact (round (min (* every 1000) (- end now)))))
                  (loop (+ checks 1) said))])))))]
    [(or every label) (%raise "job-wait: every: and label: are for until:")]
    [(equal? kind "message")
     (when (or handle seconds)
       (%raise "job-wait: kind: \"message\" takes no handle or seconds; bound it with timeout-ms:"))
     (%host-call "agent_message.wait"
                 (%options (hash 'timeout_ms (%integer "job-wait" "timeout-ms:" timeout-ms))
                           'sender sender
                           'sender_role sender-role))]
    [(or timeout-ms sender sender-role)
     (%raise "job-wait: timeout-ms:, sender: and sender-role: are for kind: \"message\" (timeout-ms: also for until:)")]
    [(not handle) (%raise "job-wait: pass the job's handle, or kind: \"message\"")]
    [else
     (unless (or (not seconds) (and (number? seconds) (>= seconds 0)))
       (error 'job-wait "seconds must be a non-negative number"))
     (let ([kind (%job-kind "job-wait" handle kind)]
           [bounded (or seconds 10)])
       (cond
         [(equal? kind "cell") (%cell "wait" (%job-id "job-wait" handle 'cell) bounded)]
         [(equal? kind "bash")
          (%job-bash "job-wait" "bash-wait" (hash 'job (%bash-job "job-wait" handle) 'seconds seconds))]
         [(equal? kind "child")
          (%job-children "job-wait" handle (exact (round (* bounded 1000))))]
         [else (%job-none "job-wait" kind)]))]))

;; Stop a job: a cell is interrupted, a bash job's process group signalled
;; (signal:, grace-ms:), a child's turn aborted (deleted with delete: #t),
;; a rizin session closed (#t, or #f when there is no such
;; session), a worktree deleted (#t; unmerged changes refuse it unless
;; force: #t).
(define/kw (job-cancel handle
                    kind: [kind #f]
                    signal: [signal #f]
                    grace-ms: [grace-ms #f]
                    delete: [delete-child #f]
                    force: [force #f])
  (let ([kind (%job-kind "job-cancel" handle kind)])
    (%job-only "job-cancel" kind "signal:" signal "bash")
    (%job-only "job-cancel" kind "grace-ms:" grace-ms "bash")
    (%job-only "job-cancel" kind "delete:" delete-child "child")
    (%job-only "job-cancel" kind "force:" force "worktree")
    (cond
      [(equal? kind "cell") (%cell "cancel" (%job-id "job-cancel" handle 'cell))]
      [(equal? kind "bash")
       (%job-bash "job-cancel" "bash-kill"
                  (%options (hash 'job (%bash-job "job-cancel" handle))
                            'signal signal 'grace-ms grace-ms))]
      [(equal? kind "child")
       (let ([target (%child-selector "job-cancel" handle)])
         (if delete-child
             (%field (%host-call "rlm.delete_subagent" (hash 'target target)) 'subagent)
             (%host-call "rlm.abort" (hash 'target target))))]
      [(equal? kind "rz") (%rz "job-cancel" "close" (hash 'session (%rz-id handle)))]
      [(equal? kind "worktree")
       (%job-worktree "job-cancel" "worktree-remove"
                      (hash 'target (if (string? handle) (trim handle) handle)
                            'force (if force #t #f)))]
      [else (%job-none "job-cancel" kind)])))

;; The jobs of one kind as their kind lists them, or the background work's
;; under its kind: {cell, bash, child}. persistent: #t lists the
;; bash persistent shells. kind: "agents" is the family roster, read as
;; `%agent-roster` reads it: `target`, children:, recent:, limit: and
;; max-chars: are its options.
(define/kw (job-list [target #f]
                  kind: [kind #f]
                  persistent: [persistent #f]
                  children: [children #f]
                  recent: [recent #f]
                  limit: [limit #f]
                  max-chars: [max-chars #f])
  (let ([kind (cond
                [persistent (%job-kind "job-list" #f (or kind "bash"))]
                [kind (%job-kind "job-list" #f kind)]
                [else #f])])
    (%job-only "job-list" kind "persistent:" persistent "bash")
    (%job-only "job-list" kind "a target" target "agents")
    (%job-only "job-list" kind "children:" children "agents")
    (%job-only "job-list" kind "recent:" recent "agents")
    (%job-only "job-list" kind "limit:" limit "agents")
    (%job-only "job-list" kind "max-chars:" max-chars "agents")
    (cond
      ;; `let*`: the kinds are read in this order on every engine (a call's
      ;; arguments are evaluated in no set order on Chez).
      [(not kind)
       (let* ([cell (job-list kind: "cell")]
              [bash (job-list kind: "bash")]
              [child (job-list kind: "child")])
         (%object 'cell cell 'bash bash 'child child))]
      [(equal? kind "cell") (%cell "list")]
      [(equal? kind "bash")
       (%job-bash "job-list" (if persistent "bash-persistent-shells" "bash-jobs") (hash))]
      [(equal? kind "child")
       (%field (%host-call "rlm.collect" (hash 'targets '() 'timeout_ms 0)) 'results)]
      [(equal? kind "rz") (%rz "job-list" "sessions" (hash))]
      [(equal? kind "worktree") (%job-worktree "job-list" "worktree-list" (hash))]
      [else (%agent-roster "job-list" target children recent limit max-chars)])))
