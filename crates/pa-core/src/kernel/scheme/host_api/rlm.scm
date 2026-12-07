;; Children, sessions, and the transcript: the `rlm.*` host requests.

;; The improved `task`: the deeper prompt (mode: "deepen"), or a delegation
;; brief checked against the repository from cwd: (mode: "brief"). With
;; status: #t and no task, where the armed acceptance checks stand:
;; {status, checks, rounds, max_rounds, running, last}. A check round's
;; report is stored under the "out:<id>" handle its notice names, read with
;; `output-read`.
(define/kw (better [task #f] cwd: [cwd #f] mode: [mode #f] status: [status #f])
  (cond
    [(and status (or task cwd mode)) (error 'better "status: takes no task, cwd: or mode:")]
    [status (%host-call "better.checks" (%hash))]
    [(not task) (error 'better "pass the task to improve, or status: #t")]
    [else
     (%field (%host-call "better.run" (%options (%hash 'task task 'mode (or mode "deepen")) 'cwd cwd))
             'rewrite)]))

;; Spawn a child on `prompt` and return its handle once the task is admitted:
;; {rlm_child_id, name, session_dir, model, queued_ms}. name: is required
;; and unique among siblings; model: is a "provider/model" selector;
;; better: #t first checks the prompt as a brief (see `better`). With
;; root: #t it creates and prompts a resident top-level daemon session
;; instead: {active_session_id, session_id, name, session_file, model}.
;; With approaches: (2 to 6 distinct strings) it fans `prompt` out instead,
;; one child per approach in its own worktree, and returns the ranked table
;; once check: has run in every checkout (`%hypotheses-run`); better: #t
;; then checks each child's brief. The fan-out names each child and gives it
;; its checkout and the session's model, so it takes no name:, model:,
;; thinking:, cwd: or root:; check: and timeout-ms: go with it only. Given a
;; list of tasks instead of one prompt (each an alist with name and prompt,
;; and optional model and thinking; 1 to 6 of them), it spawns them together
;; and returns one table once all have settled or timeout-ms: (default
;; 1800000) has passed: a row per task in order (`%rlm-spawn-tasks`); worktree: #t
;; starts each of those children in a worktree of its own, named after its task.
(define/kw (rlm-spawn prompt
                   name: [name #f]
                   model: [model #f]
                   thinking: [thinking #f]
                   cwd: [cwd #f]
                   better: [check-brief #f]
                   root: [root #f]
                   approaches: [approaches #f]
                   check: [check #f]
                   timeout-ms: [timeout-ms #f]
                   worktree: [worktree #f])
  (cond
    [(and (pair? prompt) (list? prompt))
     (when (or name model thinking cwd check-brief root approaches check)
       (error 'rlm-spawn "a task list names each task's child and model itself, so it takes only timeout-ms: and worktree:"))
     (%rlm-spawn-tasks prompt (or timeout-ms 1800000) worktree)]
    [worktree (error 'rlm-spawn "worktree: goes with a task list")]
    [(and approaches (or name model thinking cwd root))
     (error 'rlm-spawn "approaches: names each child and gives it its own worktree, so it takes no name:, model:, thinking:, cwd: or root:")]
    [approaches (%hypotheses-run prompt approaches check (or timeout-ms 1800000) check-brief)]
    [(or check timeout-ms) (error 'rlm-spawn "check: and timeout-ms: go with approaches:")]
    [else
     (let ([kwargs (%options (%hash) 'name name 'model model 'thinking thinking 'cwd cwd)]
           [prompt (if check-brief (better prompt cwd: cwd mode: "brief") prompt)])
       (cond
         [root (%host-call "rlm.create_session" (%hash 'prompt prompt 'kwargs kwargs))]
         [(not (string? name)) (error 'rlm-spawn "name: is required and must be a string")]
         ;; The wire type stays "rlm.run": hosts of every version answer it.
         [else (%host-call "rlm.run" (%hash 'prompt prompt 'kwargs kwargs))]))]))

;; The most tasks one task list spawns.
(define %spawn-tasks-max 6)

;; One task of a task list, checked: (name prompt model thinking).
(define (%spawn-task task)
  (unless (and (list? task) (for-all pair? task))
    (error 'rlm-spawn "each task is an alist with name and prompt, and optionally model and thinking" task))
  (for-each
    (lambda (entry)
      (unless (memq (car entry) '(name prompt model thinking))
        (error 'rlm-spawn (string-append "a task takes name, prompt, model and thinking, not "
                                         (to-string (car entry))))))
    task)
  (let ([text (lambda (key required)
                (let ([value (%field task key #f)])
                  (cond
                    [(string? value) value]
                    [(and (not value) (not required)) #f]
                    [else (error 'rlm-spawn (string-append "a task's " (symbol->string key)
                                                           " must be a string"))])))])
    (list (text 'name #t) (text 'prompt #t) (text 'model #f) (text 'thinking #f))))

;; Task `task`'s worktree (named after it) when `worktree?`, as `par-map settle: #t` gives
;; an outcome: ((ok . #t) (value . worktree)), ((ok . #t) (value . #f)) without one, or
;; ((ok . #f) (error . "text")) when it could not be made (the task is then refused).
(define (%task-checkout task worktree?)
  (guard (raised [#t (list (cons 'ok #f) (cons 'error (%condition-text raised)))])
    (list (cons 'ok #t)
          (cons 'value
                (and worktree?
                     ;; `worktree-create` (host_api/worktree.scm, loaded after this file).
                     (%kernel-reply
                       (%worktree-call "worktree-create"
                                       (value->jsexpr-string
                                         (%hash 'name (car task) 'base "HEAD"
                                                'carry_changes #t)))))))))

;; Spawn `tasks` together and return their table once every child has settled or
;; `timeout-ms` has passed: per task, in order, {name, status, answer, error,
;; rlm_child_id, worktree}, `status` "done", "error", "cancelled", "running" (still at the
;; timeout), or "refused" (its spawn, or its worktree, was refused: `error` says why). With
;; `worktree?` each child starts in a worktree of its own (`worktree` on its row, #f without
;; one; a refused task's worktree is removed). The parent's cell collects the children
;; itself, so none of them sends it a settle notice.
(define (%rlm-spawn-tasks tasks timeout-ms worktree?)
  (unless (<= 1 (length tasks) %spawn-tasks-max)
    (error 'rlm-spawn (string-append "a task list holds 1 to "
                                     (number->string %spawn-tasks-max) " tasks")))
  (let* ([tasks (map %spawn-task tasks)]
         ;; One after another: a worktree is a write of the repository. A task
         ;; named as an earlier one is refused here, in task order, before any
         ;; child is spawned: the spawns run together, and which of two
         ;; children of one name the host admitted first is not task order.
         [checkouts
          (let loop ([tasks tasks] [named '()] [checkouts '()])
            (if (null? tasks)
                (reverse checkouts)
                (let ([name (caar tasks)])
                  (loop (cdr tasks)
                        (cons name named)
                        (cons (if (member name named)
                                  (list (cons 'ok #f)
                                        (cons 'error
                                              (string-append "an earlier task of this list is named "
                                                             name)))
                                  (%task-checkout (car tasks) worktree?))
                              checkouts)))))]
         [spawned
          (map (lambda (checkout outcome) (if (%field checkout 'ok) outcome checkout))
               checkouts
               (par-map
                 (lambda (task)
                   (let ([checkout (car task)] [task (cdr task)])
                     (and (%field checkout 'ok)
                          (%host-call "rlm.run"
                                      (%hash 'prompt (cadr task)
                                             'kwargs (%options
                                                       (%hash 'name (car task) 'fanOut #t
                                                             'fanOutSize (length tasks))
                                                       'model (caddr task)
                                                       'thinking (cadddr task)
                                                       'cwd (let ([wt (%field checkout 'value)])
                                                              (and wt (%field wt 'path)))))))))
                 (map cons checkouts tasks)
                 settle: #t))]
         [worktrees
          (map (lambda (checkout outcome)
                 (let ([wt (and (%field checkout 'ok) (%field checkout 'value))])
                   (cond
                     [(not wt) #f]
                     [(%field outcome 'ok) wt]
                     ;; Its spawn was refused: `job-cancel` on the worktree.
                     [else (%kernel-reply
                             (%worktree-call "worktree-remove"
                                             (value->jsexpr-string
                                               (%hash 'target (%field wt 'name) 'force #t))))
                           #f])))
               checkouts
               spawned)]
         [ids (filter string?
                      (map (lambda (outcome)
                             (and (%field outcome 'ok)
                                  (%field (%field outcome 'value) 'rlm_child_id)))
                           spawned))]
         [rows (if (null? ids)
                   '()
                   (%field (%host-call "rlm.collect"
                                       (%hash 'targets ids
                                              'timeout_ms (%integer "rlm-spawn" "timeout-ms:"
                                                                    timeout-ms)))
                           'results))])
    (map (lambda (task outcome wt)
           (if (%field outcome 'ok)
               (let* ([id (%field (%field outcome 'value) 'rlm_child_id)]
                      [row (find (lambda (row) (equal? (%field row 'rlm_child_id) id)) rows)])
                 (list (cons 'name (car task))
                       (cons 'status (if row (%field row 'status) "running"))
                       (cons 'answer (and row (%field row 'answer_text #f)))
                       (cons 'error (and row (%field row 'error #f)))
                       (cons 'rlm_child_id id)
                       (cons 'worktree wt)))
               (list (cons 'name (car task))
                     (cons 'status "refused")
                     (cons 'answer #f)
                     (cons 'error (%field outcome 'error))
                     (cons 'rlm_child_id #f)
                     (cons 'worktree #f))))
         tasks
         spawned
         worktrees)))

;; End the turn once this cell's batch settles. Raises where the host cannot.
(define (end-turn)
  (%host-call "rlm.end_turn" (%hash)))

;; One bounded judgment call by the session's model: it sees `question`,
;; `options` (2 to 16 distinct strings) and context:, and the chosen option
;; comes back verbatim. The host prints one [decide] line per decision, and
;; counts a cell's decisions under its id.
(define/kw (rlm-decide question options context: [context #f])
  (let ([reply (%host-call "rlm.decide"
                           (%options (%hash 'question question 'options options 'cell (%cell "id"))
                                     'context context))])
    (when (string? (%field reply 'row #f))
      (displayln (%field reply 'row)))
    (list-ref options (%field reply 'index))))

;; One stateless question to the session's own model: it sees `prompt` and
;; context: (a text to read, up to 400,000 characters), never the
;; conversation, and its answer comes back as a string. max-tokens: bounds the
;; answer (default 4000). Billed to the session and held to its spending caps.
;; A `map` of it over a list (or `par-map`) asks the questions together. model: (a
;; "provider/model" selector) asks another signed-in model the settings allow instead.
(define/kw (rlm-query prompt context: [context #f] max-tokens: [max-tokens #f] model: [model #f])
  (%field (%host-call "rlm.query"
                      (%options (%hash 'prompt prompt)
                                'context context
                                'maxTokens (and max-tokens
                                                (%integer "rlm-query" "max-tokens:" max-tokens))
                                'model model))
          'text))

;; One transcript read: this session's, a family member's (`agent`), or a
;; past session's of this project (`session`: a search hit or its id).
(define (%transcript who start limit role agent session)
  (let ([request (%hash 'start (%integer who "start:" start)
                       'limit (%integer who "limit:" limit)
                       'roles (if (string? role) (list role) role))])
    (cond
      [(and agent session) (error who "pass agent: or session:, not both")]
      [session
       (%host-call "rlm.session.saved_messages"
                   (%field-set request
                               'session
                               (if (%object? session) (%field session 'session_id) session)))]
      [agent
       (%host-call "agent_observe.session_messages"
                   (%field-set request 'target (%child-selector who agent)))]
      [else (%host-call "rlm.session.messages" request)])))

;; A tool result's text: its content string, or its text blocks joined.
(define (%tool-result-text message)
  (let ([content (%field message 'content)])
    (if (string? content)
        content
        (text-join (map (lambda (block) (%field block 'text))
                          (filter (lambda (block) (equal? (%field block 'type #f) "text"))
                                  content))
                     "\n"))))

;; One tool result's full text by its tool call id. A row the host has not
;; loaded (compacted away in a windowed session) is found by paging the
;; transcript's tool results, newest first, 50 at a time.
(define (%history-tool-result tool-call-id)
  (let ([reply (%host-call "rlm.session.tool_result" (%hash 'toolCallId tool-call-id))])
    (if (%field reply 'found)
        (%field reply 'text)
        (let older ([end (%field (%transcript "history-read" 0 0 "toolResult" #f #f) 'total)])
          (when (<= end 0)
            (error 'history-read (string-append "no tool result in this session has the id "
                                  tool-call-id)))
          (let* ([start (max 0 (- end 50))]
                 [found (filter (lambda (row)
                                  (equal? (%field (%field row 'message) 'toolCallId #f) tool-call-id))
                                (%field (%transcript "history-read" start (- end start) "toolResult" #f #f)
                                        'messages))])
            (if (null? found)
                (older start)
                (%tool-result-text (%field (car (reverse found)) 'message))))))))

;; Rows start: onward (from the end when negative), at most limit:, of the
;; transcript messages whose role matches role: (a glob or a list of globs):
;; {total, rows}, `total` the count of every matching message and `rows` a
;; list of {index, id, message}, oldest first. tool-call: reads one tool
;; result's full text instead. search: reads no transcript: it lists the past
;; sessions of this project whose messages mention every word of the query,
;; at most limit: of them, as {session_id, title, created_at, updated_at,
;; match_count, message_count, snippets}; it takes none of the paging options.
(define/kw (history-read start: [start #f]
                      limit: [limit 10]
                      role: [role #f]
                      agent: [agent #f]
                      session: [session #f]
                      tool-call: [tool-call #f]
                      search: [search #f])
  (cond
    [(and search (or start role agent session tool-call))
     (error 'history-read "search: takes only limit:; drop start:, role:, agent:, session: and tool-call:")]
    [search
     (%field (%host-call "rlm.session.search"
                         (%hash 'query search 'limit (%integer "history-read" "limit:" limit)))
             'hits)]
    [tool-call
     (if (or agent session)
         (error 'history-read "tool-call: reads this session's own transcript; drop agent: and session:")
         (%history-tool-result tool-call))]
    [else
     (let* ([start (or start -10)]
            [role (or role "*")]
            [reply (%transcript "history-read" start limit role agent session)]
            [messages (%field reply 'messages)])
       ;; A read of rows shows on the cell's card: how many, from where, of how
       ;; many. A count (limit: 0) shows nothing.
       (unless (equal? limit 0)
         (%cell "transcript-read"
                (%options (%hash 'returned (length messages)
                                'first (if (null? messages) (void) (%field (car messages) 'index))
                                'total (%field reply 'total)
                                'roles (if (string? role) (list role) role))
                          'agent (and (or agent session) (%field reply 'agent #f)))))
       (%object 'total (%field reply 'total) 'rows messages))]))
