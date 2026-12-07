;; Talking to the user: questions and the todo list (a ping is
;; `agent-send to: 'user`, in agents.scm).

;; One option of a form's question: the `value` its answer carries, the
;; `label` the user reads (the value when absent), and a line of
;; `description:` under it.
(define/kw (choice value [label #f] description: [description #f])
  (unless (string? value)
    (error 'choice "a choice's value is a string"))
  (%options (%object 'value value) 'label label 'description description))

;; One question of a form `ask` takes: the `key` its answer is named by,
;; the `text`, and its `kind:`: 'text (typed), 'single or 'multi (one or
;; any of `choices:`, strings or `choice`s), 'yes-no, or 'deck (yes, no or
;; skip for each of `cards:`). The kind is 'single with choices and 'text
;; without. `recommended:` is preselected, and is the answer on a timeout
;; or when nobody can answer.
(define/kw (question key text choices: [choices #f] kind: [kind #f] recommended: [recommended (void)] cards: [cards #f])
  (let ([kind (or kind (if choices 'single 'text))])
    (unless (memq kind '(text single multi yes-no deck))
      (error 'question "kind: is 'text, 'single, 'multi, 'yes-no or 'deck"))
    (unless (or (symbol? key) (string? key))
      (error 'question "a question's key is a symbol or a string"))
    (unless (string? text)
      (error 'question "a question's text is a string"))
    (let ([made (%options (%object 'key (if (symbol? key) key (string->symbol key)) 'text text 'kind kind)
                          'choices choices 'cards cards)])
      ;; #f is a recommendation too (a yes/no question's no).
      (if (%void? recommended) made (%field-set made 'recommended recommended)))))

;; A question's answer as the host takes it: a list of strings.
(define (%ask-wire kind value)
  (cond
    [(eq? kind 'yes-no) (list (if value "yes" "no"))]
    [(or (not value) (null? value)) #f]
    [(eq? kind 'deck)
     (map (lambda (card) (cond [(eq? card 'skip) "skip"] [card "yes"] [else "no"])) value)]
    [(list? value) value]
    [else (list value)]))

;; A question's answer as the cell reads it, from the host's strings.
(define (%ask-read kind answer)
  (case kind
    [(multi) answer]
    [(yes-no) (equal? (car answer) "yes")]
    [(deck) (map (lambda (card)
                   (cond [(equal? card "yes") #t] [(equal? card "no") #f] [else 'skip]))
                 answer)]
    [else (car answer)]))

;; Ask the user and wait for the answer. `question` is the text of one
;; question: {status, answer}. `choices` (a list of at least two strings)
;; makes it a choice question; without them the user types free text.
;; multi: #t lets the user pick any number of choices (the answer is then a
;; list). default: is the answer on a timeout or when nobody can answer.
;; Or `question` is a list of `question`s, asked as one form: {status,
;; answers, notes}, `answers` an alist from each answered question's key to
;; its answer, `notes` the user's notes on options; a note's 'images are the
;; handles of the images the user attached to it, which this cell attaches
;; to its result as attach-image does, or, on a session whose model takes no
;; images, its 'description is the imageModel setting's description of them,
;; as attach-image gives. context: is markdown
;; shown above the questions; timeout: is in seconds. status is
;; "answered", "declined", "timed_out", "no_user", "interrupted" (the user
;; started a message of their own: the answers so far), or "cancelled".
(define/kw (ask question [choices #f] multi: [multi #f] default: [default #f] timeout: [timeout #f] context: [context #f])
  (let ([send (lambda (items)
                (%host-call "question.ask"
                            (%options (%hash 'id (%fresh-id) 'items items)
                                      'context context
                                      'timeoutSeconds (and timeout (max 1 (exact (round timeout)))))))]
        [listed (lambda (value) (if (or (null? value) (eq? value 'null)) '() value))])
    (cond
      [(string? question)
       (when (and multi (not choices))
         (error 'ask "multi: needs choices"))
       (let* ([reply (send (list (%options (%hash 'text question
                                                  'kind (cond [(not choices) "text"] [multi "multi"] [else "single"]))
                                           'choices choices
                                           'default (and default (if (list? default) default (list default))))))]
              [status (%field reply 'status)]
              [answer (listed (%field reply 'answer))])
         ;; The settled question shows on the cell's card.
         (%cell "question" (%hash 'text question 'status status 'answer answer))
         (%object 'status status
                  'answer (cond
                            [(null? answer) (and multi (equal? status "answered") '())]
                            [multi answer]
                            [else (car answer)])))]
      [else
       (when (or choices multi default)
         (error 'ask "a form of questions takes no choices, multi: or default: of its own; give each question its own"))
       (let* ([questions (if (%object? question) (list question) question)]
              [kinds (map (lambda (q)
                            (unless (and (%object? q) (%field-entry q 'key) (%field-entry q 'text))
                              (error 'ask "each question of a form is made with `question`"))
                            (%field q 'kind 'text))
                          questions)]
              [reply (send (map (lambda (q kind)
                                  (%options (%hash 'key (symbol->string (%field q 'key))
                                                   'text (%field q 'text)
                                                   'kind (if (eq? kind 'yes-no) "yes_no" (symbol->string kind)))
                                            'choices (%field q 'choices #f)
                                            'default (let ([entry (%field-entry q 'recommended)])
                                                       (and entry (%ask-wire kind (cdr entry))))
                                            'cards (%field q 'cards #f)))
                                questions kinds))]
              [status (%field reply 'status)]
              [given (cons (listed (%field reply 'answer)) (map listed (listed (%field reply 'more '()))))]
              [keys (map (lambda (q) (%field q 'key)) questions)]
              [answers (let loop ([keys keys] [kinds kinds] [given given] [answers '()])
                         (if (or (null? keys) (null? given))
                             (reverse answers)
                             (loop (cdr keys) (cdr kinds) (cdr given)
                                   (if (null? (car given))
                                       answers
                                       (cons (cons (car keys) (%ask-read (car kinds) (car given))) answers)))))]
              ;; Whether the session's model takes images (asked only for a note with some).
              [sees (lambda ()
                      (let ([input (%field (%host-request "model.info" (%hash 'type "model.info")) 'input #f)])
                        (and (list? input) (member "image" input) #t)))]
              [notes (map (lambda (note)
                            (let* ([images (listed (%field note 'images '()))]
                                   [described (and (pair? images)
                                                   (%cell "note-images" images (sees)))])
                              (%options (%object 'question (list-ref keys (%field note 'item))
                                                 'choice (%field note 'choice)
                                                 'note (%field note 'note))
                                        'images (and (pair? images) images)
                                        'description (and (string? described) described))))
                          (listed (%field reply 'notes '())))])
         (%cell "question"
                (%hash 'text (%field (car questions) 'text)
                       'status status
                       'answer (car given)
                       'items (map (lambda (q at)
                                     (%hash 'text (%field q 'text)
                                            'answer (if (< at (length given)) (list-ref given at) '())))
                                   questions
                                   (iota (length questions)))))
         (%object 'status status 'answers answers 'notes notes))])))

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
