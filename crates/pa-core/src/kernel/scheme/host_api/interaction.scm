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
;; whole list returned. Each item is its text, or a hash with 'text and
;; optional 'id, 'status ("pending", "in_progress", "done") and 'note. An
;; empty list clears it. With merge: #t the list is kept and each item (one
;; hash or a list of them) changes the item its 'id names: its 'status,
;; 'text, or 'note ("" clears the note).
(define/kw (todo [items #f] merge: [merge #f])
  (cond
    [(and merge (not items)) (error 'todo "merge: needs at least one item to change")]
    [(not items) (%host-call "todo.get" (%hash))]
    [merge
     (let ([changes (if (%object? items) (list items) items)])
       (when (null? changes)
         (error 'todo "merge: needs at least one item to change"))
       (fold-left (lambda (latest change)
                (unless (and (%object? change) (%field-entry change 'id))
                  (error 'todo "with merge: each item is a hash or alist with the 'id it changes"))
                (let ([fields (%field-remove change 'id)])
                  (when (null? (%object-fields fields))
                    (error 'todo "a merge: item changes at least one of 'status, 'text, 'note"))
                  (for-each (lambda (key)
                              (unless (member key (list 'status 'text 'note))
                                (error 'todo (string-append "a merge: item takes 'id, 'status, 'text and 'note, not '"
                                                      (symbol->string key)))))
                            (map (lambda (field) (if (string? (car field)) (string->symbol (car field)) (car field)))
                                 (%object-fields fields)))
                  (%todo-changed (%host-call "todo.update" (%field-set fields 'id (%field change 'id))))))
              #f
              changes))]
    [else
     (%todo-changed
      (%host-call "todo.set"
                  (%hash 'items (map (lambda (item) (if (string? item) (%hash 'text item) item)) items))))]))

;; The user ping `agent-send to: 'user` absorbed, kept callable for one
;; release as a deprecated alias (`deprecated/aliases.txt`); the next release
;; deletes it.
(define/kw (notify message level: [level "info"])
  (%deprecated "notify")
  (agent-send message to: 'user level: level))

;; The todo functions `todo` replaced, kept callable for one release as
;; deprecated aliases (`deprecated/aliases.txt`); the next release deletes
;; them.
(define/kw (todo-set items merge: [merge #f])
  (%deprecated "todo-set")
  (todo items merge: merge))

(define (todo-get)
  (%deprecated "todo-get")
  (todo))
