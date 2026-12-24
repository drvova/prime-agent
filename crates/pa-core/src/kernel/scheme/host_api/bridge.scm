;; Shared plumbing for the host API: every function below it is a thin
;; wrapper that builds a payload, sends one typed host request, and shapes
;; the reply. Names starting with % are internal.

;; JSON numbers arrive as floats; whole ones become exact integers again, so
;; a count prints as 3 and can be sent back where the host wants an integer.
;; Through lists and an object's alist alike.
(define (%exact-integers value)
  (cond
    [(and (number? value) (inexact? value) (integer? value)) (exact value)]
    [(pair? value) (cons (%exact-integers (car value)) (%exact-integers (cdr value)))]
    [else value]))

;; The reply of a function the kernel runs itself: its value, or its error
;; raised.
(define (%kernel-reply reply-json)
  (let ([reply (%json-decode reply-json)])
    (cond
      [(assq 'error reply) => (lambda (refusal) (%raise (cdr refusal)))]
      [else (%exact-integers (cdr (assq 'value reply)))])))

;; Send `payload` as the host request `type` and return its reply. The type
;; rides in the payload too (some handlers read it there), set last so a
;; payload key cannot reroute the request.
(define (%host-call type payload)
  (%exact-integers (%host-request type (%field-set payload 'type type))))

;; `payload` (a hash or an alist) plus each `key value` pair whose value was
;; given: #f, void (an omitted keyword argument) and a reply's null add
;; nothing.
(define (%options payload . entries)
  (let loop ([payload payload] [entries entries])
    (if (null? entries)
        payload
        (loop (let ([value (cadr entries)])
                (if (or (%void? value) (not value) (eq? value 'null))
                    payload
                    (%field-set payload (car entries) value)))
              (cddr entries)))))

;; `value` as the exact integer the host expects (8.0 becomes 8), or an error
;; naming the argument.
(define (%integer who name value)
  (if (and (number? value) (integer? value))
      (exact value)
      (error who (string-append name " must be an integer"))))

;; The host selector of a family member: a name or id string, or a row that
;; carries one (a spawn handle, a subagent row, a collect result).
(define (%child-selector who target)
  (cond
    [(string? target) (text-trim target)]
    [(and (%object? target) (%field-entry target 'rlm_child_id)) (%field target 'rlm_child_id)]
    [else
     (error who "the target must be a name, an id, a spawn handle, or a subagent row")]))
