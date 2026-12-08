;; The Scheme side of the native tools, after `%native-call`.
(define (%native operation options)
  (let ([reply (%native-call operation options)])
    (cond
      [(assq 'error reply) => (lambda (refusal) (%native-raise (cdr refusal)))]
      [else (cdr (assq 'value reply))])))

;; The options of a call: the keywords `pairs` gives (each name, then its
;; value; one left at its default, `(void)`, is not given).
(define (%tool-options . pairs)
  (let loop ([rest pairs] [given (%hash)])
    (if (null? rest)
        given
        (loop (cddr rest)
              (if (%void? (cadr rest)) given (%hash-insert given (car rest) (cadr rest)))))))

(define/kw (fs-read path start: [start (void)] end: [end (void)] outline: [outline (void)])
  (%native "fs-read"
           (%hash-insert (%tool-options 'start start 'end end 'outline outline) 'path path)))

(define/kw (fs-grep pattern
                 path: [path (void)] glob: [glob (void)] type: [file-type (void)]
                 case: [case-mode (void)] literal: [literal (void)] word: [word (void)]
                 multiline: [multiline (void)] context: [context (void)]
                 before: [before (void)] after: [after (void)] hidden: [hidden (void)]
                 gitignore: [gitignore (void)] max-results: [max-results (void)]
                 max-per-file: [max-per-file (void)] max-columns: [max-columns (void)])
  (%native "fs-grep"
           (%hash-insert (%tool-options 'path path 'glob glob 'type file-type 'case case-mode
                                        'literal literal 'word word 'multiline multiline
                                        'context context 'before before 'after after
                                        'hidden hidden 'gitignore gitignore
                                        'max-results max-results 'max-per-file max-per-file
                                        'max-columns max-columns)
                         'pattern pattern)))

(define/kw (fs-find path: [path (void)] glob: [glob (void)] name: [name (void)]
                 kind: [kind (void)] ignore-case: [ignore-case (void)]
                 max-depth: [max-depth (void)] hidden: [hidden (void)]
                 gitignore: [gitignore (void)] max-results: [max-results (void)])
  (%native "fs-find"
           (%tool-options 'path path 'glob glob 'name name 'kind kind 'ignore-case ignore-case
                          'max-depth max-depth 'hidden hidden 'gitignore gitignore
                          'max-results max-results)))
