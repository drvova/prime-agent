;; Rizin: the `rz-*` functions over the kernel's rizin sessions (listed and
;; closed by the job verbs, `jobs/api.scm`). Each sends
;; one operation and returns its reply; a failure raises an error that
;; starts with the function's name. Names starting with % are internal.

(define (%rz who operation options)
  (let ([reply (%rz-call operation options)])
    (cond
      [(assq 'error reply) => (lambda (refusal) (%native-raise (string-append who ": " (cdr refusal))))]
      [else (cdr (assq 'value reply))])))

;; The id in a session (the row rz-open returned), or the id itself.
(define (%rz-id session)
  (if (%object? session) (%field session 'session) session))

;; Start a rizin on `target` (a path, a URI such as "malloc://512" or
;; "gdb://host:port", a pid with debug: #t, or "--" for no file) and return
;; the session: {session, target, pid, version, debug, write, alive, reason,
;; output}. write: opens for writing, debug: starts the target under the
;; debugger with args: (a list of strings) and its stdin read from stdin:
;; (a file; nothing by default), arch:, bits: and base: override what the
;; file says, raw: loads no binary info, analyze: runs `aaa` first, and
;; flags: (a list of strings) are further rizin options.
(define/kw (rz-open target
                 write: [write #f]
                 debug: [debug #f]
                 args: [args (list)]
                 arch: [arch #f]
                 bits: [bits #f]
                 base: [base #f]
                 raw: [raw #f]
                 analyze: [analyze #f]
                 stdin: [stdin #f]
                 flags: [flags (list)]
                 timeout-ms: [timeout-ms 120000])
  (%rz "rz-open"
       "open"
       (%hash 'target target
             'write write
             'debug debug
             'args args
             'arch arch
             'bits bits
             'base base
             'raw raw
             'analyze analyze
             'stdin stdin
             'flags flags
             'timeout-ms timeout-ms)))

;; Run one rizin command line and return what it printed, errors included.
;; With json: #t, run a command's JSON form and return the parsed value:
;; alists keyed by rizin's own names, lists, the symbol null for null and
;; for no output.
(define/kw (rz-cmd session command json: [json #f] timeout-ms: [timeout-ms 120000])
  (%rz "rz-cmd"
       (if json "cmdj" "cmd")
       (%hash 'session (%rz-id session) 'command command 'timeout-ms timeout-ms)))

;; Deprecated aliases (`deprecated/aliases.txt`): each prints its notice
;; once. `(job-list kind: "rz")` lists this kernel's sessions, each
;; {session, target, pid, version, debug, write, alive, reason}, and
;; `(job-cancel session)` kills a session's rizin and whatever it started.
(define (rz-sessions)
  (%deprecated "rz-sessions")
  (%rz "rz-sessions" "sessions" (%hash)))

(define (rz-close session)
  (%deprecated "rz-close")
  (%rz "rz-close" "close" (%hash 'session (%rz-id session))))

(define/kw (rz-cmdj session command timeout-ms: [timeout-ms 120000])
  (%deprecated "rz-cmdj")
  (rz-cmd session command json: #t timeout-ms: timeout-ms))
