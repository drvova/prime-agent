;; usage.ss: which names a cell calls, read by the kernel's own reader (prelude/read.ss), for the
;; golden corpus's report (usage.rs). Evaluated in a sandbox beside the prelude, never a
;; session's.
;;
;; `(%usage text)` answers, as lines in a UTF-8 bytevector, `D name` for each name the text
;; defines at top level (`(define name ...)`, `(define (name ...) ...)`) and `C name` for each
;; identifier at the head of a list in code position: not in quoted or quasiquoted data (an
;; unquote inside a quasiquotation is not counted), and not one of the dialect's special forms.
;; A text the reader refuses defines and calls nothing.
(define %usage-forms
  '(quote quasiquote syntax quasisyntax))

(define %usage-special
  '(if define let begin lambda quote set! require syntax-rules define-syntax
    unquote unquote-splicing unsyntax unsyntax-splicing))

(define (%usage text)
  (string->utf8
    (guard (c [#t ""])
      (let-values ([(forms mark) (%read-source text)])
        (call-with-string-output-port
          (lambda (port)
            (define (line kind name)
              (put-string port kind)
              (put-string port (symbol->string name))
              (put-char port #\newline))
            (for-each
              (lambda (form)
                (when (and (pair? form) (eq? (car form) 'define) (pair? (cdr form)))
                  (let ([target (cadr form)])
                    (cond
                      [(and (pair? target) (symbol? (car target))) (line "D " (car target))]
                      [(symbol? target) (line "D " target)]
                      [else #f]))))
              forms)
            (let walk ([pending forms])
              (when (pair? pending)
                (let ([datum (car pending)])
                  (if (and (pair? datum) (not (memq (car datum) %usage-forms)))
                      (begin
                        (when (and (symbol? (car datum)) (not (memq (car datum) %usage-special)))
                          (line "C " (car datum)))
                        (walk (let spread ([items datum] [rest (cdr pending)])
                                (cond
                                  [(pair? items) (cons (car items) (spread (cdr items) rest))]
                                  [(null? items) rest]
                                  [else (cons items rest)]))))
                      (walk (cdr pending))))))))))))
