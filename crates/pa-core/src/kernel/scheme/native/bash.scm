;; The Scheme side of `bash` and its jobs, after the native bridge.
(define (%bash-job who job)
  (cond [(string? job) job]
        [(and (%object? job) (string? (%field job 'job #f))) (%field job 'job)]
        [else (%native-raise (string-append who ": expected a job id or a row with a 'job"))]))

;; A newly parsed test summary, and the git guard's recovery note, print
;; with the cell's output.
(define (%bash-settled result)
  (if (and (%object? result) (%field-entry result 'announce))
      (begin (displayln (%field result 'announce)) (%field-remove result 'announce))
      result))

(define/kw (bash command
              timeout-ms: [timeout-ms (void)] wait-ms: [wait-ms (void)]
              background: [background (void)] persistent: [persistent (void)]
              detach: [detach (void)] elevated: [elevated (void)]
              allow-destructive: [allow-destructive (void)])
  (%bash-settled
   (%native "bash"
            (%hash-insert (%tool-options 'timeout-ms timeout-ms 'wait-ms wait-ms
                                         'background background 'persistent persistent
                                         'detach detach 'elevated elevated
                                         'allow-destructive allow-destructive)
                         'command command))))
