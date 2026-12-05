;; errors.ss: the kernel's errors are Chez's conditions.
;;
;; Everything a cell can raise is a Chez condition (or, with `raise`, any value): a builtin's own
;; (`(car 5)`), `error`'s, and the kernel's, raised as `&assertion` or `&error` conditions with a
;; who, a message and irritants. A cell that ends with one shows the text Chez's REPL shows for
;; it (`display-condition`), which `%condition-text` builds with the kernel's printer, so the
;; values in it are written as a result is (print-level 3, print-length 6, as Chez's):
;;
;;   Exception in car: 5 is not a pair
;;   Exception in f: bad thing with irritant 42
;;   Exception: variable x is not bound
;;   Exception occurred with non-condition value oops
;;
;; A condition also prints as that text, so `(to-string e)` of a caught error is the text.
;;
;; For later prelude files: `(%raise-type who template irritant ...)` raises an `&assertion`
;; whose message is a format template (`"~s is not a pair"`), as Chez's builtins raise theirs;
;; `%raise-generic` an `&error`. `(%raise-text text)` raises a kernel function's one-string
;; error: its leading `who: ` is the condition's who (`fs-read: no such file` is `Exception in
;; fs-read: no such file`).

(define %chez-assertion-violationf assertion-violationf)
(define %chez-errorf errorf)
(define %chez-assertion-violation assertion-violation)

;; Chez's REPL text of a raised value.
(define (%condition-text c)
  (cond
    [(not (condition? c))
     (string-append "Exception occurred with non-condition value " (%print-brief c 'write))]
    [(message-condition? c)
     (let* ([who (and (who-condition? c) (condition-who c))]
            [who (cond
                   [(symbol? who) (symbol->string who)]
                   [(and (string? who) (not (string=? who ""))) who]
                   [else #f])]
            [message (%condition-message-text c)])
       (string-append
         (if (and (warning? c) (not (serious-condition? c))) "Warning" "Exception")
         (if who (string-append " in " who) "")
         (if (string=? message "") "" (string-append ": " message))))]
    [else (call-with-string-output-port (lambda (port) (display-condition c port)))]))

;; A condition's message as its text shows it: a format template filled in with its irritants,
;; or the message with ` with irritant x` (` with irritants (x y)`) after it.
(define (%condition-message-text c)
  (let ([message (condition-message c)]
        [irritants (if (irritants-condition? c) (condition-irritants c) '())])
    (or (and (format-condition? c) (list? irritants) (%format-brief message irritants))
        (cond
          [(not (string? message)) (%print-brief message 'display)]
          [(null? irritants) message]
          [(and (pair? irritants) (null? (cdr irritants)))
           (string-append message " with irritant " (%print-brief (car irritants) 'write))]
          [else (string-append message " with irritants " (%print-brief irritants 'write))]))))

;; `template` with its directives filled from `arguments`, each value written by the kernel's
;; printer: `~s` (`~:s`, a symbol's name) written, `~a` displayed, `~d` a number, `~%` a line
;; break, `~~` a tilde. #f for any other directive or a count that does not match, which
;; leaves the message to be shown with its irritants.
(define (%format-brief template arguments)
  (let ([n (string-length template)])
    (let loop ([i 0] [arguments arguments] [acc '()])
      (cond
        [(= i n) (and (null? arguments) (apply string-append (reverse acc)))]
        [(and (char=? (string-ref template i) #\~) (< (+ i 1) n))
         (let* ([colon (char=? (string-ref template (+ i 1)) #\:)]
                [at (if colon (+ i 2) (+ i 1))]
                [directive (and (< at n) (char-downcase (string-ref template at)))])
           (case directive
             [(#\%) (loop (+ at 1) arguments (cons "\n" acc))]
             [(#\~) (loop (+ at 1) arguments (cons "~" acc))]
             [(#\s #\a #\d)
              (and (pair? arguments)
                   (let ([value (car arguments)])
                     (loop (+ at 1) (cdr arguments)
                           (cons (cond
                                   [(and colon (symbol? value)) (symbol->string value)]
                                   [(char=? directive #\a) (%print-brief value 'display)]
                                   [else (%print-brief value 'write)])
                                 acc))))]
             [else #f]))]
        [else (loop (+ i 1) arguments (cons (string (string-ref template i)) acc))]))))

(%printer-extend! condition? (lambda (c mode recur) (%condition-text c)))

;; The text a raised value's condition text is raised again from, where it crosses to the host
;; and back (`%raise-text` reads its who back): the text after `Exception in ` or
;; `Exception: `.
(define (%condition-raise-text c)
  (let ([text (%condition-text c)])
    (cond
      [(%starts-with? text "Exception in ") (substring text 13 (string-length text))]
      [(%starts-with? text "Exception: ") (substring text 11 (string-length text))]
      [else text])))

;; The kernel's raises: an `&assertion` (a bad argument) or an `&error`, from `who` (a symbol
;; or string), with a format template and its irritants. Given one string alone, they raise it
;; as `%raise-text` does.
(define (%raise-type who . rest)
  (if (null? rest)
      (%raise-text-as %chez-assertion-violation who)
      (apply %chez-assertion-violationf who rest)))

(define (%raise-generic who . rest)
  (if (null? rest) (%raise-text who) (apply %chez-errorf who rest)))

;; A kernel function's one-string error: `who: message`, where `who` is one word, is raised with
;; that who; any other text as the message alone.
(define (%raise-text text) (%raise-text-as %chez-error text))

(define (%raise-text-as raise text)
  (let ([at (%who-end text)])
    (if at
        (raise (substring text 0 at) (substring text (+ at 2) (string-length text)))
        (raise #f text))))

;; Where a leading `who` ends: the index of the first `: ` when every character before it is
;; one an identifier is made of, else #f.
(define (%who-end text)
  (let ([n (string-length text)])
    (let loop ([i 0])
      (cond
        [(>= (+ i 1) n) #f]
        [(and (> i 0) (char=? (string-ref text i) #\:) (char=? (string-ref text (+ i 1)) #\space))
         i]
        [(let ([c (string-ref text i)])
           (or (char-alphabetic? c) (char-numeric? c) (memv c '(#\- #\! #\? #\* #\< #\> #\= #\/
                                                                 #\+ #\. #\% #\_))))
         (loop (+ i 1))]
        [else #f]))))

;; A cell's reference to a name nothing binds, refused before any of the cell runs, as Chez
;; words an unbound variable.
(define (%raise-free-identifier name)
  (%chez-error #f (string-append "variable " (symbol->string name) " is not bound")))

;; `error` is Chez's: `(error who message irritant ...)`. For one release the R7RS form
;; `(error message irritant ...)` (a string first and no string after it) raises the same
;; error without a who, with a notice.
(define (error . arguments)
  (if (and (pair? arguments) (string? (car arguments))
           (or (null? (cdr arguments)) (not (string? (cadr arguments)))))
      (begin
        (#{%semantics-notice pa-kernel-%semantics-notice} 'error #f)
        (apply %chez-error #f arguments))
      (apply %chez-error arguments)))

(define (error-object? value) (condition? value))

(define (error-object-message value)
  (if (and (condition? value) (message-condition? value))
      (%condition-message-text value)
      (%raise-type 'error-object-message "~s is not a condition with a message" value)))

(define (raise-error value)
  (if (condition? value)
      (raise value)
      (%raise-type 'raise-error "~s is not a condition" value)))

;; The kernel's own raises (src/kernel/scheme/host_api.rs, native.rs, mcp.rs), which a session
;; binds to its primitives: one string, raised as `%raise-text` raises it.
(define (%kernel-raise who)
  (lambda arguments
    (if (and (pair? arguments) (null? (cdr arguments)) (string? (car arguments)))
        (%raise-text (car arguments))
        (%raise-type who "takes one string, given ~s" arguments))))

(define %raise (%kernel-raise '%raise))
(define %native-raise (%kernel-raise '%native-raise))
(define %mcp-raise (%kernel-raise '%mcp-raise))

;; `(with-handler handler expr ...)`: the value of the exprs, or, when they raise, the
;; handler's value for what they raised (evaluated then, as Steel's macro does).
(define-syntax with-handler
  (syntax-rules ()
    [(_ handler expr ...)
     (guard (condition [#t (handler condition)])
       expr ...)]))

(define (%string-contains? text part)
  (let ([n (string-length text)] [m (string-length part)])
    (let loop ([i 0])
      (cond
        [(> (+ i m) n) #f]
        [(string=? (substring text i (+ i m)) part) #t]
        [else (loop (+ i 1))]))))

(define (%written value) (%print value 'write))
