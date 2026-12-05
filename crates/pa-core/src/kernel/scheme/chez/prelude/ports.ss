;; ports.ss: ports over strings and bytevectors, on Chez's in-memory ports. File ports stay
;; closed: nothing a cell reaches opens anything but a string or a bytevector.
;;
;; A port prints as the kernel names it: `#<input-port:string>`, `#<output-port:string>`, a
;; bytevector port as `...:bytevector>`, and the cell's own output port as
;; `#<output-port:opaque>`. The end of file prints as `(eof)`.

(define %chez-read read)
(define %chez-read-char read-char)
(define %chez-peek-char peek-char)
(define %chez-write-char write-char)
(define %chez-newline newline)
(define %chez-get-output-string get-output-string)
(define %chez-open-input-string open-input-string)
(define %chez-open-output-string open-output-string)
(define %chez-input-port? input-port?)
(define %chez-output-port? output-port?)
(define %chez-port? port?)
(define %chez-eof-object eof-object)
(define %chez-with-output-to-string with-output-to-string)

(define %string-outputs (make-eq-hashtable))
(define %chez-close-port close-port)
(define %chez-close-input-port close-input-port)
(define %chez-close-output-port close-output-port)

(%printer-extend! %chez-port?
  (lambda (port mode recur)
    (cond
      [(and (%chez-output-port? port)
            (or (eq? port (current-output-port)) (eq? port (current-error-port))))
       "#<output-port:opaque>"]
      [(and (not (textual-port? port)) (%chez-output-port? port)) "#<output-port:bytevector>"]
      [(not (textual-port? port)) "#<input-port:bytevector>"]
      [(%chez-output-port? port) "#<output-port:string>"]
      [(eq? port (current-input-port)) "#<input-port:opaque>"]
      [else "#<input-port:string>"])))

(define (%check-port who value)
  (unless (%chez-port? value) (%not-a who value "port")))

;; The string ports whose text `read` refuses (checks.ss `%guard-datum-text`), each with the
;; error it raises. A cell's textual input ports are all made here (its own input port is
;; empty), and their text never changes, so it is scanned once, as the port is made. Only a
;; refused port is kept, for the kernel's life.
(define %refused-ports (make-eq-hashtable))

;; The text of each string port made here, for as long as the port lives: `read` passes the
;; text it reads from through the reader's refusals first (read.ss `%read-port-datum`).
(define %port-texts (make-weak-eq-hashtable))

(define open-input-string
  (lambda (text)
    (%check-string "open-input-string" text)
    (let ([port (%chez-open-input-string text)])
      (guard (refusal [(condition? refusal) (hashtable-set! %refused-ports port refusal)])
        (%guard-datum-text text 0))
      (hashtable-set! %port-texts port text)
      port)))

(define open-output-string
  (lambda ()
    (let ([port (%chez-open-output-string)])
      (hashtable-set! %string-outputs port #t)
      port)))

(define get-output-string
  (lambda (port)
    (%check-port "get-output-string" port)
    (unless (hashtable-contains? %string-outputs port)
      (%raise-type 'get-output-string "~s is not a string output port" port))
    ;; Chez's extraction empties the port; Steel's leaves what it holds.
    (let ([text (%chez-get-output-string port)])
      (put-string port text)
      text)))

(define input-port? (lambda (v) (and (%chez-port? v) (%chez-input-port? v))))
(define output-port? (lambda (v) (and (%chez-port? v) (%chez-output-port? v))))
(define port? (lambda (v) (%chez-port? v)))

(define eof-object (lambda () (%chez-eof-object)))

;; The input port of an optional port argument: the cell's (empty) input port when absent.
(define (%input-of who rest)
  (if (pair? rest)
      (begin (%check-port who (car rest)) (car rest))
      (current-input-port)))

;; The port a raw write goes to: the cell's output port, or the one given.
(define (%raw-port who rest)
  (cond
    [(null? rest) (current-output-port)]
    [(%chez-port? (car rest)) (car rest)]
    [else (%not-a who (car rest) "port")]))

(define (%output-of who rest)
  (if (pair? rest)
      (begin (%check-port who (car rest)) (car rest))
      (current-output-port)))

(define (read-char . port) (%chez-read-char (%input-of "read-char" port)))
(define (peek-char . port) (%chez-peek-char (%input-of "peek-char" port)))

;; Chez's reader, behind the reader's refusals (read.ss): a port whose text holds what Chez's
;; reader would build past the count or size guard is refused before Chez reads from it
;; (`%refused-ports`), and the text the next datum is read from passes the refusal pass, which
;; refuses Chez's own `#` forms (`#[...]` would build a record as it is read) and text nested
;; past `%source-depth` (`%read-port-datum`). The only port without a known text a cell reads
;; from is its own input port, which is empty.
(define (read . port)
  (let ([in (%input-of "read" port)])
    (let ([refusal (hashtable-ref %refused-ports in #f)])
      (when refusal (raise refusal)))
    (let ([text (hashtable-ref %port-texts in #f)])
      (cond
        [text (%read-port-datum in text)]
        [(and (textual-port? in) (not (eof-object? (%chez-peek-char in))))
         (%raise-type 'read "~s is not a port the kernel reads from" in)]
        [else (%chez-read in)]))))

(define (write-char c . port) (put-char (%output-of "write-char" port) c))
(define (newline . port)
  (put-char (%raw-port 'newline port) #\newline))

;; `display` and `write`: a value, to the cell's port or the one given.

(define display
  (case-lambda
    [(value) (put-string (current-output-port) (%print value 'display))]
    [(value port) (put-string (%raw-port 'display (list port)) (%print value 'display))]))

(define write
  (case-lambda
    [(value) (put-string (current-output-port) (%print value 'write))]
    [(value port) (put-string (%raw-port 'write (list port)) (%print value 'write))]))

;; Closing a port closes it, as Chez's does, except the session's own output ports, which
;; every later cell writes to (kernel.ss sets them here): those stay open.
(define %shared-ports '())

(define (%closing who chez)
  (lambda (port)
    (%check-port who port)
    (when (memq port %shared-ports)
      (%raise-type who "~s is the cell's own output port, which stays open" port))
    (chez port)))

(define close-port (%closing "close-port" %chez-close-port))
(define close-input-port (%closing "close-input-port" %chez-close-input-port))
(define close-output-port (%closing "close-output-port" %chez-close-output-port))
(define flush-output-port
  (lambda (port) (%check-port "flush-output-port" port) %void))

(define (with-output-to-string thunk)
  (let ([port (%chez-open-output-string)])
    (parameterize ([current-output-port port]) (thunk))
    (%chez-get-output-string port)))

(define (call-with-port port proc) (proc port))
