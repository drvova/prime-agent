;; Talking to the user: questions and the todo list (a ping is
;; `agent-send to: 'user`, in agents.scm).

;; Ask the user `question` and wait for the answer: {status, answer}.
;; `choices` (a list of at least two strings) makes it a choice question;
;; without them the user types free text. multi: #t lets the user pick any
;; number of choices (the answer is then a list). default: is the answer on
;; a timeout or when nobody can answer; timeout: is in seconds. status is
;; "answered", "declined", "timed_out", "no_user", or "cancelled"; answer is
;; a string, a list for multi:, or #f when there is none.
(define/kw (ask question [choices #f] multi: [multi #f] default: [default #f] timeout: [timeout #f])
  (when (and multi (not choices))
    (error 'ask "multi: needs choices"))
  (let* ([reply (%host-call "question.ask"
                            (%options (%hash 'id (%fresh-id)
                                            'text question
                                            'kind (cond [(not choices) "text"] [multi "multi"] [else "single"]))
                                      'choices choices
                                      'default (and default (if (list? default) default (list default)))
                                      'timeoutSeconds (and timeout (max 1 (exact (round timeout))))))]
         [status (%field reply 'status)]
         [answer (%field reply 'answer)])
    ;; The settled question shows on the cell's card.
    (%cell "question" (%hash 'text question 'status status 'answer answer))
    (%object 'status status
             'answer (cond
                       [(or (null? answer) (eq? answer 'null))
                        (and multi (equal? status "answered") '())]
                       [multi answer]
                       [else (car answer)]))))

;; A changed todo list shows on the cell's card; the list.
(define (%todo-changed todos)
  (%cell "todo" todos)
  todos)

;; The session todo list, {items}: without `items` the current list (empty
;; when none was set); with them the list is created or replaced and the
;; whole list returned. Each item is its text, or an alist with 'text and
;; optional 'id, 'status ("pending", "in_progress", "done", "dropped"),
;; 'note and 'phase; a phase is an alist with 'phase (its name) and 'items
;; (its items). An empty list clears it. One item is in progress at a
;; time. With merge: #t the list is kept and each change (one alist or a
;; list of them) changes the item its 'id or its exact 'task text names:
;; its 'status, 'text, or 'note ("" clears the note). A batch with a
;; change that does not apply changes nothing.
(define/kw (todo [items #f] merge: [merge #f])
  (cond
    [(and merge (not items)) (error 'todo "merge: needs at least one item to change")]
    [(not items) (%host-call "todo.get" (%hash))]
    [merge
     (let ([changes (if (%object? items) (list items) items)])
       (when (null? changes)
         (error 'todo "merge: needs at least one item to change"))
       (for-each
        (lambda (change)
          (unless (and (%object? change)
                       (or (%field-entry change 'id) (%field-entry change 'task)))
            (error 'todo "with merge: each change is an alist with the 'id or 'task of the item it changes"))
          (let ([fields (%field-remove (%field-remove change 'id) 'task)])
            (when (null? (%object-fields fields))
              (error 'todo "a merge: change sets at least one of 'status, 'text, 'note"))
            (for-each (lambda (key)
                        (unless (member key (list 'status 'text 'note))
                          (error 'todo (string-append "a merge: change takes 'id or 'task, then 'status, 'text and 'note, not '"
                                                (symbol->string key)))))
                      (map (lambda (field) (if (string? (car field)) (string->symbol (car field)) (car field)))
                           (%object-fields fields)))))
        changes)
       (%todo-changed (%host-call "todo.update" (%hash 'changes changes))))]
    [else
     (%todo-changed
      (%host-call "todo.set"
                  (%hash 'items (map (lambda (item) (if (string? item) (%hash 'text item) item)) items))))]))
