;; The session's own state: context, harness refinement, the goal,
;; paged-out output, and checkpoints.

;; Schedule context compaction for when the turn ends: {scheduled: #t}, or
;; {scheduled: #f, reason}. `instructions` focus the summary. With
;; #:status #t it schedules nothing and returns the context usage:
;; {tokens, context_window, percent, scheduled}.
(define (compact [instructions #f] #:status [status #f])
  (cond
    [(and status instructions) (error "compact: #:status takes no instructions")]
    [status (%host-call "compact.status" (hash))]
    [else (%host-call "compact.run" (%options (hash) 'instructions instructions))]))

;; Edit what the model re-reads: #:drop the `eval` results it names (a
;; handle, from a result's `[result <handle>]` line, or a list of them)
;; from the request view, #:restore them, or set a #:note on the result
;; #:at names (on each dropped result without #:at; "" clears one). The
;; transcript keeps every result whole. Returns {enabled, dropped, notes};
;; with #:status #t it edits nothing and returns the same.
(define (context-edit #:drop [drop #f] #:restore [restore #f] #:note [note #f] #:at [at #f] #:status [status #f])
  (cond
    [(and status (or drop restore note at)) (error "context-edit: #:status takes no other option")]
    [status (%host-call "context_edit.status" (hash))]
    [(and at (not note)) (error "context-edit: #:at names where a #:note goes")]
    [else
     (%host-call "context_edit.apply"
                 (%options (hash)
                           'drop (if (string? drop) (list drop) drop)
                           'restore (if (string? restore) (list restore) restore)
                           'note note
                           'at at))]))

;; Schedule harness refinement for when the turn ends: {scheduled: #t}, or
;; {scheduled: #f, reason}. #:global #t targets the cross-session store.
;; With #:plan-only #t nothing is scheduled: the reply is a suggested
;; diagnose, update, validate plan for the observation `instructions`, a
;; list of steps. With #:status #t it schedules nothing and returns the
;; refinement state: {pending, in_flight}.
(define (refine [instructions #f] #:status [status #f] #:global [global #f] #:plan-only [plan-only #f])
  (cond
    [(and status (or instructions global plan-only))
     (error "refine: #:status takes no instructions, #:global or #:plan-only")]
    [status (%host-call "refine.status" (hash))]
    [(and plan-only global) (error "refine: #:plan-only stores nothing, so it takes no #:global")]
    [plan-only
     (unless (string? instructions)
       (error "refine: #:plan-only needs the observation as its instructions"))
     (list (string-append "Diagnose the repeated failure or opportunity: " instructions)
           "Update the smallest useful prompt note, memory item, skill, or subagent spec."
           "Run the next action with the changed harness state, then record the outcome.")]
    [else (%host-call "refine.run" (%options (hash) 'instructions instructions 'global global))]))

;; The thread goal. Without arguments: {goal, remaining_tokens,
;; completion_budget_report}. With `objective`: start a new active goal and
;; return its state; #:check is a shell command that must exit 0 before the
;; goal completes, #:verify "judge" adds a read-only judge call, and
;; #:max-cost-usd caps the goal's spend. With #:complete #t: mark the goal
;; achieved; on a checked goal `verification` says whether the claim passed
;; and what remains.
(define (goal [objective #f]
              #:token-budget [token-budget #f]
              #:check [check #f]
              #:verify [verify #f]
              #:max-cost-usd [max-cost-usd #f]
              #:complete [complete #f])
  (cond
    [(and complete (or objective token-budget check verify max-cost-usd))
     (error "goal: #:complete takes no objective, #:token-budget, #:check, #:verify or #:max-cost-usd")]
    [complete (%host-call "goal.complete" (hash))]
    [objective
     (%host-call "goal.create"
                 (%options (hash 'objective objective)
                           'token_budget (and token-budget (%integer "goal" "#:token-budget" token-budget))
                           'check check
                           'verify verify
                           'max_cost_usd max-cost-usd))]
    [(or token-budget check verify max-cost-usd)
     (error "goal: #:token-budget, #:check, #:verify and #:max-cost-usd start a goal, so they need its objective")]
    [else (%host-call "goal.get" (hash))]))

;; One paged-out output read, or an error saying why the handle has no
;; stored text.
(define (%ctx-read who type payload)
  (let ([reply (%host-call type payload)])
    (if (equal? (hash-ref reply 'state) "stored")
        reply
        (error (string-append who ": " (hash-ref reply 'handle) " is " (hash-ref reply 'state)
                              (if (string? (hash-try-get reply 'reason))
                                  (string-append " (" (hash-ref reply 'reason) ")")
                                  "")
                              "; re-run the command to see its output")))))

;; Lines #:start onward (0-based), at most #:lines, of a paged-out output:
;; {handle, start, end, storedLines, text, truncated, ...}. Read on from end.
;; #:tail n reads its last n lines instead; #:info #t its state and counts,
;; which never raises for a handle without stored text; #:grep pattern the
;; lines matching that regex, with #:context lines around each (default 2) and
;; at most #:max-matches (default 50): {matches, shown, text, truncated, ...}.
(define (output-read handle
                     #:start [start #f]
                     #:lines [lines #f]
                     #:tail [tail #f]
                     #:info [info #f]
                     #:grep [grep #f]
                     #:context [context #f]
                     #:max-matches [max-matches #f])
  (cond
    [(and (or context max-matches) (not grep))
     (error "output-read: #:context and #:max-matches apply with #:grep only")]
    [(and grep (or start lines tail info))
     (error "output-read: #:grep takes no #:start, #:lines, #:tail or #:info")]
    [(and info (or start lines tail))
     (error "output-read: #:info takes no #:start, #:lines or #:tail")]
    [(and tail (or start lines))
     (error "output-read: #:tail takes no #:start or #:lines")]
    [grep
     (%ctx-read "output-read"
                "ctx.grep"
                (hash 'handle handle
                      'pattern grep
                      'context (%integer "output-read" "#:context" (or context 2))
                      'max_matches (%integer "output-read" "#:max-matches" (or max-matches 50))))]
    [info (%host-call "ctx.info" (hash 'handle handle))]
    [tail
     (%ctx-read "output-read" "ctx.tail" (hash 'handle handle 'n (%integer "output-read" "#:tail" tail)))]
    [else
     (%ctx-read "output-read"
                "ctx.page"
                (hash 'handle handle
                      'start (%integer "output-read" "#:start" (or start 0))
                      'lines (%integer "output-read" "#:lines" (or lines 200))))]))

;; Snapshot the workspace now: {id, label, created_at}. #:list #t, with no
;; label, takes none and returns this session's checkpoints, oldest first.
;; #:restore id, with no label or #:list, puts the workspace back to
;; checkpoint `id` after the user confirms: {status, restored} with status
;; "restored", "declined", or "no_user"; it raises while the user has
;; restoring turned off.
(define (checkpoint [label #f] #:list [listing #f] #:restore [restore #f])
  (cond
    [(and restore (or listing label)) (error "checkpoint: #:restore takes no label or #:list")]
    [(and listing label) (error "checkpoint: #:list takes no label")]
    [restore
     (let ([reply (%host-call "checkpoint.restore" (hash 'id restore 'question_id (%fresh-id)))])
       (if (equal? (hash-ref reply 'status) "disabled")
           (%raise (string-append " " (hash-ref reply 'message)))
           reply))]
    [listing (hash-ref (%host-call "checkpoint.list" (hash)) 'checkpoints)]
    [else (hash-ref (%host-call "checkpoint.create" (hash 'label (or label ""))) 'checkpoint)]))

;; The functions `output-read #:grep` and `checkpoint` absorbed, kept
;; callable for one release as deprecated aliases (`deprecated/aliases.txt`);
;; the next release deletes them.
(define (output-grep handle pattern #:context [context 2] #:max-matches [max-matches 50])
  (%deprecated "output-grep")
  (output-read handle #:grep pattern #:context context #:max-matches max-matches))

(define (checkpoint-create [label ""])
  (%deprecated "checkpoint-create")
  (checkpoint label))

(define (checkpoint-list)
  (%deprecated "checkpoint-list")
  (checkpoint #:list #t))

(define (checkpoint-restore id)
  (%deprecated "checkpoint-restore")
  (checkpoint #:restore id))

;; The refinement functions `refine` replaced, kept callable for one release
;; as deprecated aliases (`deprecated/aliases.txt`); the next release deletes
;; them.
(define (refine-status)
  (%deprecated "refine-status")
  (refine #:status #t))

(define (refine-run [instructions #f] #:global [global #f] #:plan-only [plan-only #f])
  (%deprecated "refine-run")
  (refine instructions #:global global #:plan-only plan-only))

;; The goal functions `goal` replaced, kept callable for one release as
;; deprecated aliases (`deprecated/aliases.txt`); the next release deletes
;; them.
(define (goal-get)
  (%deprecated "goal-get")
  (goal))

(define (goal-create objective
                     #:token-budget [token-budget #f]
                     #:check [check #f]
                     #:verify [verify #f]
                     #:max-cost-usd [max-cost-usd #f])
  (%deprecated "goal-create")
  (goal objective #:token-budget token-budget #:check check #:verify verify #:max-cost-usd max-cost-usd))

(define (goal-complete)
  (%deprecated "goal-complete")
  (goal #:complete #t))
