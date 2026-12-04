;; strings.ss: Steel's string, character and symbol builtins
;; (steel-core 0.8.3 src/primitives/strings.rs, symbols.rs).
;;
;; Steel's strings are Rust strings: a bound or an index is checked against the string's
;; length in UTF-8 bytes before it is counted in characters (`bounds` in strings.rs), and a
;; search or a split works on the text as Rust's `str` methods do (an empty pattern matches
;; between every two characters).

(define %chez-string-ref string-ref)
(define %chez-substring substring)
(define %chez-string->list string->list)
(define %chez-string->number string->number)
(define %chez-number->string number->string)
(define %chez-string->symbol string->symbol)
(define %chez-symbol->string symbol->string)
(define %chez-make-string make-string)
(define %chez-string->utf8 string->utf8)
(define %chez-string=? string=?)
(define %chez-string<? string<?)
(define %chez-string>? string>?)
(define %chez-string<=? string<=?)
(define %chez-string>=? string>=?)
(define %chez-char=? char=?)
(define %chez-char<? char<?)
(define %chez-char>? char>?)
(define %chez-char<=? char<=?)
(define %chez-char>=? char>=?)
(define %chez-string-upcase string-upcase)
(define %chez-string-downcase string-downcase)
(define %chez-string-foldcase string-foldcase)
(define %chez-char-foldcase char-foldcase)
(define %chez-integer->char integer->char)

;; How Steel converts an argument it reads as a string, a character or a machine integer.
(define (%check-string who value)
  (unless (string? value) (%not-a who value "string")))

(define (%check-char who value)
  (unless (char? value) (%raise-type (string-append who ": Expected character"))))

(define (%expected-number who value)
  (%raise-type (string-append who ": Expected number, found: " (%written value))))

(define (%check-isize who value)
  (unless (%isize? value) (%expected-number who value)))

(define (%check-usize who value)
  (unless (%usize? value) (%expected-number who value)))

;; A rest argument Steel reads as a string, a character or an integer: no builtin's name.
(define (%rest-string value)
  (unless (string? value)
    (%raise-type (string-append "Cannot convert steel value: " (%written value) " to steel string"))))

(define (%rest-char value)
  (unless (char? value)
    (%raise-conversion
      (string-append "Cannot convert steel value: " (%written value) " to steel character"))))

(define (%rest-int value)
  (unless (%isize? value)
    (%raise-conversion
      (string-append "Cannot convert steel value: " (%written value) " to steel int"))))

;; A `#[function]` with rest arguments: fewer than `required` is `label expected N arguments,
;; got M`.
(define (%required label required arguments)
  (when (< (length arguments) required)
    (%raise-arity (%arity-text 'got label required (length arguments)))))

(define (%utf8-length text) (bytevector-length (string->utf8 text)))

;; strings.rs `bounds`: the characters from `i` to `j` (or the end), checked as Steel checks
;; them.
(define (%string-bounds text i j name)
  (let ([bytes (%utf8-length text)] [chars (string-length text)])
    (when (< i 0)
      (%raise-contract (string-append name ": bounds must be non-negative: left: " (%count i))))
    (when (> i bytes)
      (%raise-generic (string-append name ": index out of bounds: left bound: " (%count i)
                                     ", string length: " (%count bytes))))
    (when j
      (when (< j 0)
        (%raise-contract (string-append name ": bounds must be non-negative: right: " (%count j))))
      (when (> i j)
        (%raise-generic (string-append name ": left bound must be less than or equal to the "
                                       "right bound: left: " (%count i) ", right: " (%count j)))))
    (when (> i chars)
      (%raise-generic (string-append name ": index out of bounds: left bound: " (%count i))))
    (when (and j (> j chars))
      (%raise-generic (string-append name ": index out of bounds: right bound: " (%count j))))
    (%chez-substring text i (or j chars))))

;; Rust's `str::find`: the index of `part` in `text` from `start`, or #f.
(define (%string-find text part start)
  (let ([n (string-length text)] [m (string-length part)])
    (let loop ([i start])
      (cond
        [(> (+ i m) n) #f]
        [(let check ([k 0])
           (or (= k m)
               (and (char=? (string-ref text (+ i k)) (string-ref part k)) (check (+ k 1)))))
         i]
        [else (loop (+ i 1))]))))

;; Rust's `str::split`: the pieces between each match, an empty pattern matching between
;; every two characters and at both ends.
(define (%string-split text pattern)
  (if (string=? pattern "")
      (append (list "") (%chez-map string (%chez-string->list text)) (list ""))
      (let loop ([start 0] [acc '()])
        (let ([at (%string-find text pattern start)])
          (if at
              (loop (+ at (string-length pattern))
                    (%chez-cons (%chez-substring text start at) acc))
              (%chez-reverse (%chez-cons (%chez-substring text start (string-length text)) acc)))))))

(define (%rust-whitespace? c) (char-whitespace? c))

(define (%trim-start text)
  (let ([n (string-length text)])
    (let loop ([i 0])
      (if (and (< i n) (%rust-whitespace? (string-ref text i)))
          (loop (+ i 1))
          (%chez-substring text i n)))))

(define (%trim-end text)
  (let loop ([i (string-length text)])
    (if (and (> i 0) (%rust-whitespace? (string-ref text (- i 1))))
        (loop (- i 1))
        (%chez-substring text 0 i))))

(define (%starts-with? text prefix)
  (and (<= (string-length prefix) (string-length text))
       (string=? (%chez-substring text 0 (string-length prefix)) prefix)))

(define (%ends-with? text suffix)
  (let ([n (string-length text)] [m (string-length suffix)])
    (and (<= m n) (string=? (%chez-substring text (- n m) n) suffix))))

(define-syntax %string-function
  (syntax-rules ()
    [(_ name label (param ...) body ...)
     (define name
       (%builtin got label (param ...)
         (%check-string label param) ...
         body ...))]))

(%string-function trim "trim" (text) (%trim-end (%trim-start text)))
(%string-function trim-start "trim-start" (text) (%trim-start text))
(%string-function trim-end "trim-end" (text) (%trim-end text))

(%string-function trim-start-matches "trim-start-matches" (text pattern)
  (if (string=? pattern "")
      text
      (let loop ([text text])
        (if (%starts-with? text pattern)
            (loop (%chez-substring text (string-length pattern) (string-length text)))
            text))))

(%string-function trim-end-matches "trim-end-matches" (text pattern)
  (if (string=? pattern "")
      text
      (let loop ([text text])
        (if (%ends-with? text pattern)
            (loop (%chez-substring text 0 (- (string-length text) (string-length pattern))))
            text))))

(%string-function split-whitespace "split-whitespace" (text)
  (let ([n (string-length text)])
    (let loop ([i 0] [start #f] [acc '()])
      (cond
        [(= i n)
         (%chez-reverse (if start (%chez-cons (%chez-substring text start i) acc) acc))]
        [(%rust-whitespace? (string-ref text i))
         (loop (+ i 1) #f (if start (%chez-cons (%chez-substring text start i) acc) acc))]
        [else (loop (+ i 1) (or start i) acc)]))))

(%string-function split-many "split-many" (text pattern) (%string-split text pattern))

(%string-function split-once "split-once" (text pattern)
  ;; Steel turns the `None` of no match into #t.
  (let ([at (%string-find text pattern 0)])
    (if (not at)
        #t
         (list (%chez-substring text 0 at)
               (%chez-substring text (+ at (string-length pattern)) (string-length text))))))

(%string-function starts-with? "starts-with?" (text prefix) (%starts-with? text prefix))
(%string-function ends-with? "ends-with?" (text suffix) (%ends-with? text suffix))
(%string-function string-contains? "string-contains?" (text part)
  (and (%string-find text part 0) #t))

(%string-function string-replace "string-replace" (text from to)
  (%join (%string-split text from) to))

(%string-function utf8-length "utf8-length" (text) (%utf8-length text))
(%string-function string-upcase "string-upcase" (text) (%chez-string-upcase text))
(%string-function string-downcase "string-downcase" (text) (%chez-string-downcase text))
(%string-function string-foldcase "string-foldcase" (text) (%chez-string-foldcase text))
(define string->upper string-upcase)
(define string->lower string-downcase)

(%string-function string->int "string->int" (text)
  (let* ([n (string-length text)]
         [start (if (and (> n 0) (memv (string-ref text 0) '(#\+ #\-))) 1 0)])
    (if (and (> n start)
             (let loop ([i start])
               (or (= i n) (and (char<=? #\0 (string-ref text i) #\9) (loop (+ i 1))))))
        (let ([value (%chez-string->number (if (char=? (string-ref text 0) #\+)
                                               (%chez-substring text 1 n)
                                               text))])
          (if (%isize? value) value (%raise-type "could not convert number to integer")))
        (%raise-type "could not convert number to integer"))))

(define int->string
  (%builtin got "int->string" (value)
    (%check-isize "int->string" value)
    (%chez-number->string value)))

(define string-ref
  (%builtin got "string-ref" (text index)
    (%check-string "string-ref" text)
    (set! index (%usize-wrap "string-ref" index))
    (if (and (< index (%utf8-length text)) (< index (string-length text)))
        (%chez-string-ref text index)
        (%raise-generic (string-append "string-ref: index out of bounds: index: " (%count index)
                                       ", string length: " (%count (%utf8-length text)))))))

(define (substring . arguments)
  (%required "substring" 2 arguments)
  (let ([text (car arguments)] [i (cadr arguments)] [rest (cddr arguments)])
    (%check-string "substring" text)
    (%check-isize "substring" i)
    (for-each %rest-int rest)
    (when (> (length rest) 1) (%raise-arity "substring expects 1 or 2 arguments"))
    (%string-bounds text i (and (pair? rest) (car rest)) "substring")))

;; `(name text [start [end]])` over the characters `bounds` selects.
(define (%ranged name convert)
  (lambda arguments
    (%required name 1 arguments)
    (let ([text (car arguments)] [rest (cdr arguments)])
      (%check-string name text)
      (for-each %rest-int (if (> (length rest) 2) (list (car rest) (cadr rest)) rest))
      (when (> (length rest) 2)
        (%raise-arity (if (string=? name "string->list")
                          "string->list expects up to 3 arguments"
                          (string-append name " expects up to 3 parameters"))))
      (convert (%string-bounds text (if (pair? rest) (car rest) 0)
                               (and (pair? rest) (pair? (cdr rest)) (cadr rest))
                               name)))))

(define string->list (%ranged "string->list" (lambda (text) (%chez-string->list text))))
(define string->vector (%ranged "string->vector" (lambda (text) (list->vector (%chez-string->list text)))))
(define string->bytes (%ranged "string->bytes" %chez-string->utf8))
(define string->utf8 string->bytes)

(define (make-string . arguments)
  (%required "make-string" 1 arguments)
  (%guard-count (car arguments))
  (%check-usize "make-string" (car arguments))
  (let ([fill (cdr arguments)])
    (when (pair? fill) (%rest-char (car fill)))
    (when (and (pair? fill) (pair? (cdr fill)))
      (%raise-arity (string-append "make-string expected 1 or 2 arguments, got an additional "
                                   "argument " (%written (cadr fill)))))
    (%chez-make-string (car arguments) (if (pair? fill) (car fill) #\nul))))

(define string-push
  (%builtin got "string-push" (text addition)
    (cond
      [(not (string? text))
       (%raise-type (string-append "string-push expected a string, found: " (%written text)))]
      [(char? addition) (string-append text (string addition))]
      [(string? addition) (string-append text addition)]
      [else (%raise-type (string-append "string-push expects either a string or character, found: "
                                        (%written addition)))])))

(define (string-join . arguments)
  (%required "string-join" 1 arguments)
  (let ([strings (car arguments)] [rest (cdr arguments)])
    (unless (list? strings)
      (%raise-type (string-append "string-join: Unable to convert SteelVal to List, found: "
                                  (%written strings))))
    (when (pair? rest) (%rest-string (car rest)))
    (unless (for-all string? strings) (%raise-type "string-join: expected a list of strings"))
    (%join strings (if (pair? rest) (car rest) ""))))

;; Steel's comparisons of strings, characters and symbols: at least one argument, each
;; converted as it is reached, #f as soon as a pair is out of order.
(define (%monotonic convert key ordered?)
  (lambda arguments
    (when (null? arguments) (%raise-arity "expected at least one argument"))
    (convert (car arguments))
    (let loop ([last (key (car arguments))] [rest (cdr arguments)])
      (cond
        [(null? rest) #t]
        [else
         (convert (car rest))
         (let ([item (key (car rest))])
           (and (ordered? last item) (loop item (cdr rest))))]))))


(define string=? (%monotonic %rest-string id %chez-string=?))
(define string<? (%monotonic %rest-string id %chez-string<?))
(define string>? (%monotonic %rest-string id %chez-string>?))
(define string<=? (%monotonic %rest-string id %chez-string<=?))
(define string>=? (%monotonic %rest-string id %chez-string>=?))
(define string-ci=? (%monotonic %rest-string %chez-string-foldcase %chez-string=?))
(define string-ci<? (%monotonic %rest-string %chez-string-foldcase %chez-string<?))
(define string-ci>? (%monotonic %rest-string %chez-string-foldcase %chez-string>?))
(define string-ci<=? (%monotonic %rest-string %chez-string-foldcase %chez-string<=?))
(define string-ci>=? (%monotonic %rest-string %chez-string-foldcase %chez-string>=?))
(define char=? (%monotonic %rest-char id %chez-char=?))
(define char<? (%monotonic %rest-char id %chez-char<?))
(define char>? (%monotonic %rest-char id %chez-char>?))
(define char<=? (%monotonic %rest-char id %chez-char<=?))
(define char>=? (%monotonic %rest-char id %chez-char>=?))
(define char-ci=? (%monotonic %rest-char char-foldcase %chez-char=?))
(define char-ci<? (%monotonic %rest-char char-foldcase %chez-char<?))
(define char-ci>? (%monotonic %rest-char char-foldcase %chez-char>?))
(define char-ci<=? (%monotonic %rest-char char-foldcase %chez-char<=?))
(define char-ci>=? (%monotonic %rest-char char-foldcase %chez-char>=?))

(define (%rest-symbol value)
  (unless (symbol? value)
    (%raise-conversion
      (string-append "Cannot convert steel value: " (%written value) " to steel symbol"))))

(define symbol=? (%monotonic %rest-symbol id eq?))

;; Characters.
(define-syntax %char-function
  (syntax-rules ()
    [(_ name label (param) body ...)
     (define name (%builtin got label (param) (%check-char label param) body ...))]))

(%char-function char-digit? "char-digit?" (c) (char<=? #\0 c #\9))
(%char-function char->number "char->number" (c)
  (and (char<=? #\0 c #\9) (- (char->integer c) (char->integer #\0))))
(%char-function char-whitespace? "char-whitespace?" (c) (%rust-whitespace? c))
(%char-function char-foldcase "char-foldcase" (c) (%chez-char-foldcase c))

(define integer->char
  (%builtin got "integer->char" (n)
    (unless (and (integer? n) (exact? n)) (%expected-number "integer->char" n))
    (let ([n (modulo n (expt 2 32))])
      (if (or (> n #x10FFFF) (<= #xD800 n #xDFFF))
          (%raise-conversion (string-append "integer " (%count n)
                                            " is out of range for a character"))
          (%chez-integer->char n)))))

;; Symbols.
(define string->symbol
  (%builtin exactly "string_to_symbol" (text)
    (if (string? text)
        (%chez-string->symbol text)
        (%raise-type (string-append "steel->string: expected string, found "
                                    (%written text))))))

(define string->uninterned-symbol
  (%builtin got "string->uninterned-symbol" (text)
    (%check-string "string->uninterned-symbol" text)
    (%chez-string->symbol text)))

(define symbol->string
  (%builtin exactly "symbol_to_string" (symbol)
    (if (symbol? symbol)
        (%chez-symbol->string symbol)
        (%raise-type (string-append "symbol->string expected a symbol, found "
                                    (%written symbol))))))

(define (concat-symbols . symbols)
  (if (for-all symbol? symbols)
      (%chez-string->symbol (apply string-append (%chez-map %chez-symbol->string symbols)))
      (%raise-type (string-append "concat-symbol expected only symbols, found ["
                                  (%join (%chez-map %debug symbols) ", ") "]"))))

;; Numbers as text. `number->string` writes a float as Rust's `{:?}` and other radixes in
;; lowercase digits; `string->number` reads Steel's number syntax, where `_` may separate
;; digits, and refuses an exact number over the size guard (checks.ss `%guard-number-text`).
(define (%radix who rest)
  (and (pair? rest)
       (begin
         (%rest-int (car rest))
         (let ([radix (car rest)])
           (unless (<= 2 radix 16)
             (%raise-contract
               (string-append "radix value given to string->number must be between 2 and 16, "
                              "found: " (%count radix))))
           radix))))

(define (%number-text n radix)
  (cond
    [(and (real? n) (inexact? n)) (%number->string n)]
    [(not (real? n))
     (let ([re (real-part n)] [im (imag-part n)])
       (string-append (%number-text re radix)
                      (if (or (negative? im) (and (inexact? im) (not (%chez-finite? im)))) "" "+")
                      (%number-text im radix) "i"))]
    [(and radix (not (= radix 10))) (%chez-string-downcase (%chez-number->string n radix))]
    [else (%chez-number->string n)]))

(define (number->string . arguments)
  (%required "number->string" 1 arguments)
  (let ([radix (%radix "number->string" (cdr arguments))] [n (car arguments)])
    (if (number? n)
        (%number-text n radix)
        (%raise-type (string-append "number->string expects a number type, found: "
                                    (%written n))))))

(define (string->number . arguments)
  (%required "string->number" 1 arguments)
  (let ([text (car arguments)])
    (%check-string "string->number" text)
    (let* ([radix (%radix "string->number" (cdr arguments))]
           [plain (if (and (%string-find text "_" 0)
                           (> (string-length text) 0)
                           (not (char=? (string-ref text 0) #\_)))
                      (%join (%string-split text "_") "")
                      text)])
      (%guard-number-text plain (or radix 10))
      (guard (c [#t #f])
        (if radix (%chez-string->number plain radix) (%chez-string->number plain))))))
