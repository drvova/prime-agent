;; read.ss: how the kernel reads text as Scheme: a cell's, a kernel or skill source's,
;; `eval-string`'s, and what a cell's `read` takes from a string port. Chez's own reader reads
;; it, behind the kernel's refusals.
;;
;; Chez's reader is made for trusted code: some of its `#` forms name the system's internals or
;; act while they are read. `#%name` and `#2%name` name a system primitive (`($primitive name)`),
;; `#{pretty unique}` spells any generated symbol (the kernel binds its helpers under such
;; names, define.ss), `#[name field ...]` builds a record of any type registered under `name`
;; by calling its constructor as it reads (`#[$base-rtd ...]` builds a record type), and
;; `#!base-rtd` is the type of record types. So text is read in three passes, and none of
;; Chez's reader runs on text the first two have not passed:
;;
;; 1. The kernel's text guards (checks.ss `%guard-datum-text`): Chez's lexer builds an exact
;;    number of the exponent it reads (`#e1e99999999`) before anything could refuse it, so the
;;    text is refused first when it holds one over the size guard, or a vector length over the
;;    count guard. They look at every `#` in the text, inside strings and comments too.
;; 2. Chez's lexer (`read-token`) over the text: the refusal pass. Each token is one of the
;;    forms R6RS reads, or refused, naming the form and where it is: every `#` dispatch Chez
;;    adds to R6RS (`%refused-token`) and the `#!` directives (`#!fold-case`, `#!r6rs`, ...),
;;    which read as no token at all and are found in the text the lexer passed over between two
;;    tokens (`%directive-at`). It also counts how deep the text nests, so the recursive reader
;;    never sees text nested past the kernel's depth (checks.ss `%source-depth`). It reads Chez's
;;    tokens, never the raw text, so no spelling of a form reaches the reader unrefused.
;; 3. Chez's reader (`read`) reads the datums, and the kernel walks them (`%cell-datum`): each
;;    is a pair, the empty list, a symbol, a string, a character, a boolean, a number, a vector
;;    or a bytevector, or the read is refused; a `#:name` (Chez reads it as a generated symbol)
;;    is the deprecated spelling of the keyword `name:` (`%keyword-mark`, which the front end,
;;    scope.ss, writes as the keyword), and no other generated or uninterned symbol from the
;;    reader reaches the code.
;;
;; The read runs inside the cell that reads, so the cell's step budget and its stop apply.
;; Chez's reader parameters (`case-sensitive`, `print-gensym`) are the kernel's: no cell
;; reaches them. An error is Chez's (`Exception in read: unexpected end-of-file reading list`)
;; with the line and character where it is, as is a refusal; the dialect's old spellings that
;; Chez reads otherwise (a `\u{41}` escape, a `#u8(...)` bytevector, `#\null`) say how R6RS
;; writes them.

;; What a `#:name` in the text reads as, for the front end (scope.ss): the keyword `name:`,
;; spelled the old way.
(define-record-type (%keyword-mark %make-keyword-mark %keyword-mark?)
  (fields name))

;; (%read-source text) reads every datum of `text`: the list of them, and the first `#:name`
;; spelling (a string, `#:name`) or #f.
(define %read-source #f)

;; (%read-port-datum port text) reads the next datum of the string input port `port`, whose
;; text is `text`, as Chez's `read` does, after the refusal pass over the text that datum is
;; read from; a `#:name` in it is the keyword `name:`.
(define %read-port-datum #f)

(let ([read-token read-token] [read read] [open-string-input-port open-string-input-port]
      [port-position port-position] [set-port-position! set-port-position!]
      [string-ref string-ref] [string-length string-length] [substring substring]
      [char=? char=?] [char<=? char<=?] [char-numeric? char-numeric?]
      [memv memv] [memq memq] [eq? eq?]
      [car car] [cdr cdr] [cons cons] [pair? pair?] [null? null?] [symbol? symbol?]
      [string? string?] [char? char?] [boolean? boolean?] [number? number?] [vector? vector?]
      [bytevector? bytevector?] [gensym? gensym?] [symbol->string symbol->string]
      [string->symbol string->symbol] [eof-object? eof-object?] [vector-length vector-length]
      [vector-ref vector-ref] [make-vector make-vector] [vector-set! vector-set!]
      [reverse reverse] [list list] [format format] [apply apply] [errorf errorf]
      [message-condition? message-condition?] [condition-message condition-message]
      [irritants-condition? irritants-condition?] [condition-irritants condition-irritants]
      [string-append string-append] [number->string number->string] [fx+ fx+] [fx- fx-]
      [fx< fx<] [fx<= fx<=] [fx> fx>] [fx>= fx>=] [fx= fx=] [+ +] [- -] [> >] [length length]
      [equal? equal?] [list? list?] [string=? string=?] [char-whitespace? char-whitespace?]
      [condition? condition?] [lexical-violation? lexical-violation?] [raise raise])

  ;; Where `at` (a character offset) is in `text`: ` at line L, char C`, both from 1.
  (define (position text at)
    (let loop ([i 0] [line 1] [start 0])
      (if (fx< i at)
          (if (char=? (string-ref text i) #\newline)
              (loop (fx+ i 1) (fx+ line 1) (fx+ i 1))
              (loop (fx+ i 1) line start))
          (format " at line ~a, char ~a" line (fx+ 1 (fx- at start))))))

  ;; The text from `start` to `end`, cut to a readable length.
  (define (excerpt text start end)
    (if (fx> (fx- end start) 40)
        (string-append (substring text start (fx+ start 37)) "...")
        (substring text start end)))

  ;; Raises a read error: `message` at `at` in `text`.
  (define (refuse text at message)
    (errorf 'read "~a~a" message (position text at)))

  ;; The R6RS spelling of what the dialect wrote another way and Chez's lexer refuses.
  (define (hint message arguments)
    (cond
      [(and (equal? message "invalid string character \\~c") (equal? arguments '(#\u)))
       ": a code point in a string is written \\x41;"]
      [(and (equal? message "invalid sharp-sign prefix #~c") (equal? arguments '(#\u)))
       ": a bytevector is written #vu8(...)"]
      [(and (equal? message "invalid character name #\\~a") (equal? arguments '("null")))
       ": the null character is written #\\nul"]
      [else ""]))

  ;; A lexical error Chez's reader raised on a string port, `<message> at char N of <port>`,
  ;; raised again as a read error with its line and character in `text`; any other condition
  ;; as it is.
  (define (reraise c text)
    (let ([irritants (and (message-condition? c) (irritants-condition? c)
                          (condition-irritants c))])
      (if (and (equal? (condition-message c) "~? at char ~a of ~s")
               (list? irritants) (fx= (length irritants) 4))
          (let ([message (car irritants)] [arguments (car (cdr irritants))]
                [at (car (cdr (cdr irritants)))])
            (refuse text at
                    (string-append (apply format message arguments) (hint message arguments))))
          (raise c))))

  ;; Whether `text` at `at` starts with `prefix`.
  (define (starts? text at prefix)
    (let ([n (string-length prefix)])
      (and (fx<= (fx+ at n) (string-length text))
           (let loop ([i 0])
             (or (fx= i n)
                 (and (char=? (string-ref text (fx+ at i)) (string-ref prefix i))
                      (loop (fx+ i 1))))))))

  ;; Where the first `#!` directive is in `text` from `from` to `to`: text Chez's lexer passed
  ;; over between two tokens, which is whitespace, comments (`;` to the line's end, `#|...|#`
  ;; nested) and the directives (`#!r6rs`, `#!fold-case`, `#!no-fold-case`, `#!chezscheme`),
  ;; which change how the text after them reads and leave no token. Or #f.
  (define (directive-at text from to)
    (let loop ([i from])
      (cond
        [(fx>= i to) #f]
        [(char=? (string-ref text i) #\;)
         (let line ([i (fx+ i 1)])
           (cond
             [(fx>= i to) #f]
             [(memv (string-ref text i) '(#\newline #\return #\x85 #\x2028)) (loop (fx+ i 1))]
             [else (line (fx+ i 1))]))]
        [(starts? text i "#|")
         (let comment ([i (fx+ i 2)] [depth 0])
           (cond
             [(fx>= i to) #f]
             [(starts? text i "|#") (if (fx= depth 0) (loop (fx+ i 2)) (comment (fx+ i 2) (fx- depth 1)))]
             [(starts? text i "#|") (comment (fx+ i 2) (fx+ depth 1))]
             [else (comment (fx+ i 1) depth)]))]
        [(starts? text i "#!") i]
        [else (loop (fx+ i 1))])))

  ;; Why a token Chez's lexer read is refused, or #f: every `#` dispatch it reads that R6RS
  ;; does not, and braces, which Chez reads as symbols.
  (define (refused-token type value text start end)
    (cond
      [(eq? type 'atomic)
       (cond
         [(pair? value) "names a system primitive, which a cell cannot reach"]
         [(and (symbol? value) (gensym? value))
          (and (not (starts? text start "#:")) "spells a generated symbol, which a cell does not spell")]
         [(starts? text start "#!") "is one of Chez's own objects, which a cell does not read"]
         [(and (symbol? value) (memq value '({ })) (memv (string-ref text start) '(#\{ #\})))
          "is not a list delimiter: write a list in ( ) or [ ]"]
         [(and (number? value) (radix-prefix? text start))
          "has a #<n>r radix prefix, which R6RS does not read: use #x, #o, #b or #d"]
         [(and (string? value) (chez-escape? text start end))
          "has an escape R6RS does not read (an octal \\101 or \\'): write a code point as \\x41;"]
         [(and (char? value) (fx= (fx- end start) 5) (starts? text start "#\\")
               (char<=? #\0 (string-ref text (fx+ start 2)) #\7))
          "is an octal character, which R6RS does not read: write #\\x41"]
         [else #f])]
      [(memq type '(vnparen vu8nparen vfxnparen vflnparen vsnparen))
       "gives a length before the items, which R6RS does not read: write every item"]
      [(memq type '(vfxparen vflparen vsparen))
       "is one of Chez's own vector types, which a cell does not read: use #(...) or #vu8(...)"]
      [(eq? type 'record-brack) "builds a record, which a cell does not read: use the record's constructor"]
      [(eq? type 'box) "builds a box, which a cell does not read: use (box value)"]
      [(memq type '(mark insert)) "is graph syntax, which a cell does not read"]
      [(eq? type 'fasl) "is fasl syntax, which a cell does not read"]
      [else #f]))

  ;; Whether string text from `start` to `end` has an escape Chez reads and R6RS does not: an
  ;; octal one (`\101`) or `\'`.
  (define (chez-escape? text start end)
    (let loop ([i start])
      (and (fx< (fx+ i 1) end)
           (if (char=? (string-ref text i) #\\)
               (or (memv (string-ref text (fx+ i 1)) '(#\' #\0 #\1 #\2 #\3 #\4 #\5 #\6 #\7))
                   (loop (fx+ i 2)))
               (loop (fx+ i 1))))))

  ;; Whether number text at `start` has a `#<n>r` prefix (in its first two prefixes).
  (define (radix-prefix? text start)
    (let prefix ([i start] [items 0])
      (and (fx< items 2) (starts? text i "#")
           (let digits ([j (fx+ i 1)])
             (cond
               [(and (fx< j (string-length text)) (char-numeric? (string-ref text j)))
                (digits (fx+ j 1))]
               [(fx> j (fx+ i 1)) (and (fx< j (string-length text))
                                       (memv (string-ref text j) '(#\r #\R)) #t)]
               [else (prefix (fx+ i 2) (fx+ items 1))])))))

  ;; A datum completes at the level `frames` heads (each frame the prefixes waiting at its
  ;; level, innermost first): a prefix waiting takes it, and a datum comment drops it. Whether
  ;; a datum is now read whole at the top level, and the frames after.
  (define (complete frames)
    (let ([waiting (car frames)])
      (cond
        [(pair? waiting)
         (if (eq? (car waiting) 'datum-comment)
             (values #f (cons (cdr waiting) (cdr frames)))
             (complete (cons (cdr waiting) (cdr frames))))]
        [else (values (null? (cdr frames)) frames)])))

  (define (too-deep)
    (%code-too-deep ": build a deeply nested value with a loop instead of writing it out"))

  ;; The refusal pass over `text` with Chez's lexer, from `port`'s position (a string port over
  ;; `text`): to its end, or with `one?` to the end of the next datum. Raises the first refused
  ;; form, or the text nested too deep. A lexical error is the lexer's, raised as it is.
  (define (scan port text one?)
    (let loop ([gap (port-position port)] [depth 0] [quotes 0] [opens '()] [frames '(())])
      (let-values ([(type value start end) (read-token port)])
        (let ([directive (directive-at text gap start)])
          (when directive
            (refuse text directive
                    (string-append
                      (excerpt text directive (directive-end text directive))
                      " changes how the text after it reads, which a cell does not"))))
        (let ([why (refused-token type value text start end)])
          (when why
            (refuse text start (string-append (excerpt text start end) " " why))))
        (cond
          [(eq? type 'eof) #f]
          [(memq type '(lparen lbrack vparen vu8paren))
           (let ([depth (+ depth 1 quotes)])
             (when (> depth %source-depth) (too-deep))
             (loop end depth 0 (cons (+ 1 quotes) opens) (cons '() frames)))]
          [(memq type '(rparen rbrack))
           (let-values ([(done frames) (if (pair? (cdr frames))
                                           (complete (cdr frames))
                                           (values #f frames))])
             (unless (and one? done)
               (loop end (- depth (if (pair? opens) (car opens) 0)) 0
                     (if (pair? opens) (cdr opens) opens) frames)))]
          [(eq? type 'quote)
           (when (> (+ depth quotes 1) %source-depth) (too-deep))
           (loop end depth (+ quotes 1) opens (cons (cons value (car frames)) (cdr frames)))]
          [(eq? type 'dot) (loop end depth 0 opens frames)]
          [else
           (let-values ([(done frames) (complete frames)])
             (unless (and one? done)
               (loop end depth 0 opens frames)))]))))

  ;; Where a `#!` directive's word ends.
  (define (directive-end text at)
    (let loop ([i (fx+ at 2)])
      (if (and (fx< i (string-length text))
               (let ([c (string-ref text i)])
                 (not (or (char-whitespace? c) (memv c '(#\( #\) #\[ #\] #\" #\; #\#))))))
          (loop (fx+ i 1))
          i)))

  ;; A datum as the code may hold it: R6RS's types only, a `#:name` as `(keyword "name")`.
  (define (cell-datum datum keyword)
    (cond
      [(pair? datum)
       ;; The spine by a loop: a long list is not a deep one.
       (let spine ([items datum] [acc '()])
         (if (pair? items)
             (spine (cdr items) (cons (cell-datum (car items) keyword) acc))
             (let ([tail (if (null? items) '() (cell-datum items keyword))])
               (let build ([acc acc] [out tail])
                 (if (null? acc) out (build (cdr acc) (cons (car acc) out)))))))]
      [(symbol? datum)
       (cond
         [(gensym? datum) (keyword (symbol->string datum))]
         [(eq? datum (string->symbol (symbol->string datum))) datum]
         [else (errorf 'read "~s is an uninterned symbol, which a cell does not read" datum)])]
      [(vector? datum)
       (let* ([n (vector-length datum)] [out (make-vector n)])
         (let fill ([i 0])
           (when (fx< i n)
             (vector-set! out i (cell-datum (vector-ref datum i) keyword))
             (fill (fx+ i 1))))
         out)]
      [(or (null? datum) (string? datum) (char? datum) (boolean? datum) (number? datum)
           (bytevector? datum))
       datum]
      [else (errorf 'read "~s is not a datum a cell reads" datum)]))

  ;; The first `#:name` mark in `datum`, as `#:name`, or #f.
  (define (first-mark datum)
    (cond
      [(%keyword-mark? datum) (string-append "#:" (%keyword-mark-name datum))]
      [(pair? datum)
       (let spine ([items datum])
         (cond
           [(pair? items) (or (first-mark (car items)) (spine (cdr items)))]
           [(null? items) #f]
           [else (first-mark items)]))]
      [(vector? datum)
       (let loop ([i 0])
         (and (fx< i (vector-length datum))
              (or (first-mark (vector-ref datum i)) (loop (fx+ i 1)))))]
      [else #f]))

  ;; Read as data, a `#:name` is the keyword `name:` too.
  (define (keyword-data name) (string->symbol (string-append "#:" name)))

  (set! %read-source
    (lambda (text)
      (%guard-datum-text text 0)
      (guard (c [(and (condition? c) (lexical-violation? c)) (reraise c text)])
        (scan (open-string-input-port text) text #f)
        (let ([port (open-string-input-port text)])
          (let loop ([datums '()] [mark #f])
            (let ([datum (read port)])
              (if (eof-object? datum)
                  (values (reverse datums) mark)
                  (let ([datum (cell-datum datum %make-keyword-mark)])
                    (loop (cons datum datums) (or mark (first-mark datum)))))))))))

  (set! %read-port-datum
    (lambda (port text)
      ;; A lexical error stops the pass where Chez's reader, lexing the same text from the same
      ;; place, would stop too.
      (guard (c [(and (condition? c) (lexical-violation? c)) (reraise c text)])
        (let ([scanned (open-string-input-port text)])
          (set-port-position! scanned (port-position port))
          (scan scanned text #t))
        (let ([datum (read port)])
          (if (eof-object? datum) datum (cell-datum datum keyword-data)))))))
