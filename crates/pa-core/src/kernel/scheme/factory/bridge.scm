;; The factory's request primitive, defined in the host API's load order
;; (right after its bridge) because `harness-query` and `harness-put` reach
;; the machine library through it too. Every factory call sends one request
;; through `%factory-request-json` and returns its reply; a refusal raises
;; with the factory's own sentence.

(define (%factory operation payload)
  (let ([reply (string->jsexpr (%factory-request-json operation (value->jsexpr-string payload)))])
    (if (hash-contains? reply 'error)
        (%raise (string-append " " (hash-ref reply 'error)))
        (%exact-integers (hash-ref reply 'value)))))

;; `payload` plus `key value` when the value was given (#f and void add
;; nothing).
(define (%factory-with payload key value)
  (if (or (void? value) (not value))
      payload
      (hash-insert payload key value)))
