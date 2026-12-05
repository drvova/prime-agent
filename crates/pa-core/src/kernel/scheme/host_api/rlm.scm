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
;; thinking:, cwd: or root:; check: and timeout-ms: go with it only.
(define/kw (rlm-spawn prompt
                   name: [name #f]
                   model: [model #f]
                   thinking: [thinking #f]
                   cwd: [cwd #f]
                   better: [check-brief #f]
                   root: [root #f]
                   approaches: [approaches #f]
                   check: [check #f]
                   timeout-ms: [timeout-ms #f])
  (cond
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

;; The progress note `agent-send progress:` absorbed, kept callable for one
;; release as a deprecated alias (`deprecated/aliases.txt`); the next release
;; deletes it.
(define (rlm-progress-note message)
  (%deprecated "rlm-progress-note")
  (%host-call "rlm.progress.note" (%hash 'message message)))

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

;; The search `history-read search:` absorbed, kept callable for one release
;; as a deprecated alias (`deprecated/aliases.txt`); the next release deletes
;; it.
(define/kw (history-search query limit: [limit 10])
  (%deprecated "history-search")
  (history-read search: query limit: limit))

;; The `better` functions it absorbed, kept callable for one release as
;; deprecated aliases (`deprecated/aliases.txt`); the next release deletes
;; them.
(define (better-checks)
  (%deprecated "better-checks")
  (better status: #t))

(define (better-evidence handle)
  (%deprecated "better-evidence")
  (%host-call "better.evidence" (%hash 'handle handle)))
