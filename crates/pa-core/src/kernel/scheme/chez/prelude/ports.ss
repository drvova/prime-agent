;; ports.ss: Steel's ports over strings and bytevectors (steel-core 0.8.3 src/primitives/
;; ports.rs, steel-core 0.8.3 src/scheme/modules/ports.scm), on Chez's in-memory ports. File
;; ports stay closed: no builtin here opens anything but a string or a bytevector.
;;
;; A port prints as Steel names it: `#<input-port:string>`, `#<output-port:string>`, a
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

;; The bytevector output ports, each with the procedure that returns what it holds.
(define %bytevector-outputs (make-eq-hashtable))
(define %bytevector-inputs (make-eq-hashtable))
(define %string-outputs (make-eq-hashtable))
(define %chez-close-port close-port)
(define %chez-close-input-port close-input-port)
(define %chez-close-output-port close-output-port)

(%printer-extend! eof-object? (lambda (value mode recur) "(eof)"))

(%printer-extend! %chez-port?
  (lambda (port mode recur)
    (cond
      [(and (%chez-output-port? port)
            (or (eq? port (current-output-port)) (eq? port (current-error-port))))
       "#<output-port:opaque>"]
      [(hashtable-contains? %bytevector-outputs port) "#<output-port:bytevector>"]
      [(hashtable-contains? %bytevector-inputs port) "#<input-port:bytevector>"]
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

(define open-input-string
  (%builtin got "open-input-string" (text)
    (%check-string "open-input-string" text)
    (let ([port (%chez-open-input-string text)])
      (guard (refusal [(%steel-error? refusal) (hashtable-set! %refused-ports port refusal)])
        (%guard-datum-text text 0))
      port)))

(define open-output-string
  (%builtin got "open-output-string" ()
    (let ([port (%chez-open-output-string)])
      (hashtable-set! %string-outputs port #t)
      port)))

(define get-output-string
  (%builtin got "get-output-string" (port)
    (%check-port "get-output-string" port)
    (unless (hashtable-contains? %string-outputs port)
      (%raise-type "get-output-string expects an output port created with open-output-string"))
    ;; Chez's extraction empties the port; Steel's leaves what it holds.
    (let ([text (%chez-get-output-string port)])
      (put-string port text)
      text)))

(define open-input-bytevector
  (%builtin got "open-input-bytevector" (b)
    (%check-bytes "open-input-bytevector" b)
    (let ([port (open-bytevector-input-port b)])
      (hashtable-set! %bytevector-inputs port #t)
      port)))

(define open-output-bytevector
  (%builtin got "open-output-bytevector" ()
    (%chez-call-with-values open-bytevector-output-port
      (lambda (port extract)
        (hashtable-set! %bytevector-outputs port extract)
        port))))

(define get-output-bytevector
  (%builtin got "get-output-bytevector" (port)
    (%check-port "get-output-bytevector" port)
    (let ([extract (hashtable-ref %bytevector-outputs port #f)])
      (unless extract
        (%raise-type
          "get-output-bytevector expects an output port created with open-output-bytevector"))
      (let ([bytes (extract)])
        (put-bytevector port bytes)
        bytes))))

(define input-port? (%builtin got "input-port?" (v) (and (%chez-port? v) (%chez-input-port? v))))
(define output-port? (%builtin got "output-port?" (v) (and (%chez-port? v) (%chez-output-port? v))))
(define port? (%builtin got "port?" (v) (%chez-port? v)))

(define eof-object (%builtin got "eof-object" () (%chez-eof-object)))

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
    [else (%raise-type (string-append who ": Cannot convert steel value: " (%written (car rest))
                                      " to steel port"))]))

(define (%output-of who rest)
  (if (pair? rest)
      (begin (%check-port who (car rest)) (car rest))
      (current-output-port)))

(define (read-char . port) (%chez-read-char (%input-of "read-char" port)))
(define (peek-char . port) (%chez-peek-char (%input-of "peek-char" port)))

(define (read-line . port)
  (get-line (%input-of "read-line" port)))

;; ports.rs `read-line-from-port`: the line with its newline.
(define read-line-from-port
  (%builtin got "read-line-from-port" (port)
    (%check-port "read-line-from-port" port)
    (let ([line (get-line port)])
      (cond
        [(eof-object? line) line]
        [(eof-object? (%chez-peek-char port))
         ;; The last line: whether it ended with a newline is not kept by get-line.
         (string-append line "\n")]
        [else (string-append line "\n")]))))

(define (read-port-to-string . port)
  (let ([text (get-string-all (%input-of "read-port-to-string" port))])
    (if (eof-object? text) "" text)))

(define port->string read-port-to-string)

(define (write-bytevector bytes . port) (put-bytevector (%output-of "write-bytevector" port) bytes))
(define write-bytes write-bytevector)

;; Steel reads source text with its reader, which the kernel's guard keeps from text nested
;; past `%source-depth` (limits.rs `Check::Source`); Chez's reader takes it whole, and the
;; datum is refused instead. A port whose text holds what Chez's reader would build past the
;; count or size guard is refused before Chez reads from it (`%refused-ports`).
(define (read . port)
  (let ([in (%input-of "read" port)])
    (let ([refusal (hashtable-ref %refused-ports in #f)])
      (when refusal (raise refusal)))
    (let ([datum (%chez-read in)])
      (when (%nests-deeper-than? datum %source-depth)
        (%code-too-deep
          ": build a deeply nested value with a loop instead of writing it out"))
      datum)))

;; ports.scm `read-bytes` (`#%read-bytes`): up to `amount` bytes of the port, or the eof
;; object when it has none; the count is guarded as Steel's (limits.rs `Check::Size`).
(define (read-bytes amount . port)
  (%guard-count amount)
  (%check-int "read-bytes" amount)
  (let ([in (%input-of "read-bytes" port)])
    (let loop ([left amount] [bytes '()])
      (let ([byte (if (= left 0) (eof-object) (get-u8 in))])
        (if (eof-object? byte)
            (if (null? bytes) byte (u8-list->bytevector (%chez-reverse bytes)))
            (loop (- left 1) (%chez-cons byte bytes)))))))

(define read-bytevector read-bytes)

(define (read-u8 . port) (get-u8 (%input-of "read-u8" port)))
(define (peek-u8 . port) (lookahead-u8 (%input-of "peek-u8" port)))
(define read-byte read-u8)
(define peek-byte peek-u8)

(define (write-u8 byte . port) (put-u8 (%output-of "write-u8" port) byte))
(define write-byte write-u8)

(define (write-char c . port) (put-char (%output-of "write-char" port) c))
(define (write-string text . port) (put-string (%output-of "write-string" port) text))
(define (newline . port)
  (put-char (%raw-port "#%raw-write-char" port) #\newline))

;; `display` and `write`: a value, to the cell's port or the one given.
(define (%case-lambda-arity count)
  (%raise-generic (string-append " Arity mismatch in case lambda: attempted to call function "
                                 "with arg length:  " (%count count) " expecting length:  2")))

(define display
  (case-lambda
    [(value) (put-string (current-output-port) (%print value 'display))]
    [(value port) (put-string (%raw-port "#%raw-display" (list port)) (%print value 'display))]
    [arguments (%case-lambda-arity (length arguments))]))

(define write
  (case-lambda
    [(value) (put-string (current-output-port) (%print value 'write))]
    [(value port) (put-string (%raw-port "#%raw-write" (list port)) (%print value 'write))]
    [arguments (%case-lambda-arity (length arguments))]))

(define simple-display (lambda (value) (display value)))

(define write-line!
  (%builtin got "write-line!" (port value)
    (%check-port "write-line!" port)
    (put-string port (%print value 'display))
    (put-char port #\newline)))

;; Closing a port closes it, as Chez's does, except the session's own output ports, which
;; every later cell writes to (kernel.ss sets them here): those stay open.
(define %shared-ports '())

(define (%closing who chez)
  (%builtin got who (port)
    (%check-port who port)
    (when (memq port %shared-ports)
      (%raise-generic (string-append who ": the cell's own output port stays open")))
    (chez port)))

(define close-port (%closing "close-port" %chez-close-port))
(define close-input-port (%closing "close-input-port" %chez-close-input-port))
(define close-output-port (%closing "close-output-port" %chez-close-output-port))
(define flush-output-port
  (%builtin got "flush-output-port" (port) (%check-port "flush-output-port" port) %void))

(define (with-output-to-string thunk)
  (let ([port (%chez-open-output-string)])
    (parameterize ([current-output-port port]) (thunk))
    (%chez-get-output-string port)))

(define (call-with-output-string proc)
  (let ([port (open-output-string)])
    (proc port)
    (%chez-get-output-string port)))

(define (with-input-from-string text thunk)
  (parameterize ([current-input-port (open-input-string text)]) (thunk)))

(define (call-with-input-string text proc) (proc (open-input-string text)))

(define (call-with-port port proc) (proc port))

;; Steel's `print` and `println` write a value as `{:?}` shows it, to the port given or the
;; cell's.
(define print
  (case-lambda
    [(value) (put-string (current-output-port) (%debug value))]
    [(value port) (put-string (%raw-port "#%raw-write" (list port)) (%debug value))]
    [arguments (%case-lambda-arity (length arguments))]))

(define println
  (case-lambda
    [(value) (print value) (newline)]
    [(value port) (print value port) (newline port)]
    [arguments (%case-lambda-arity (length arguments))]))
(define (simple-displayln value) (display value) (newline))
