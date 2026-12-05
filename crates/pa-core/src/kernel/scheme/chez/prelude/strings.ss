;; strings.ss: the string, character and symbol builtins Chez does not have as Steel has them
;; (steel-core 0.8.3 src/primitives/strings.rs, symbols.rs).
;;
;; R6RS's and Chez's names are Chez's own procedures, with Chez's errors, except where Steel
;; takes more arguments (`substring` without its end, `string->list` with bounds). A search or
;; a split works on the text as Rust's `str` methods do (an empty pattern matches between
;; every two characters). The Steel-only names raise as Chez's builtins do.

(define %chez-string-ref string-ref)
(define %chez-substring substring)
(define %chez-string->list string->list)
(define %chez-string->number string->number)
(define %chez-number->string number->string)
(define %chez-string->symbol string->symbol)
(define %chez-string->uninterned-symbol string->uninterned-symbol)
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

(define (%check-string who value)
  (unless (string? value) (%not-a who value "string")))

(define (%check-char who value)
  (unless (char? value) (%not-a who value "character")))

;; The characters of `text` from `i` to `j` (or the end), each an index into it, `i` first.
(define (%string-bounds name text i j)
  (let ([j (or j (string-length text))])
    (unless (and (%isize? i) (%isize? j) (<= 0 i j (string-length text)))
      (%raise-type name "~s and ~s are not valid start/end indices for ~s" i j text))
    (%chez-substring text i j)))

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

(%string-function utf8-length "utf8-length" (text) (bytevector-length (%chez-string->utf8 text)))
(define string->upper %chez-string-upcase)
(define string->lower %chez-string-downcase)

(%string-function string->int "string->int" (text)
  (let* ([n (string-length text)]
         [start (if (and (> n 0) (memv (string-ref text 0) '(#\+ #\-))) 1 0)]
         [value (and (> n start)
                     (let loop ([i start])
                       (or (= i n) (and (char<=? #\0 (string-ref text i) #\9) (loop (+ i 1)))))
                     (%chez-string->number (if (char=? (string-ref text 0) #\+)
                                               (%chez-substring text 1 n)
                                               text)))])
    (if (%isize? value) value (%raise-type 'string->int "~s is not an integer's text" text))))

(define (int->string value)
  (%check-int 'int->string value)
  (%chez-number->string value))

;; `(substring text start [end])`: Chez's, the end optional.
(define substring
  (case-lambda
    [(text start)
     (%check-string 'substring text)
     (%chez-substring text start (string-length text))]
    [(text start end) (%chez-substring text start end)]))

;; `(name text [start [end]])` over the characters from `start` to `end`.
(define (%ranged name convert)
  (case-lambda
    [(text) (%check-string name text) (convert text)]
    [(text start) (%check-string name text) (convert (%string-bounds name text start #f))]
    [(text start end) (%check-string name text) (convert (%string-bounds name text start end))]))

(define string->list (%ranged 'string->list (lambda (text) (%chez-string->list text))))
(define string->vector
  (%ranged 'string->vector (lambda (text) (list->vector (%chez-string->list text)))))
(define string->bytes (%ranged 'string->bytes %chez-string->utf8))
(define string->utf8 string->bytes)

;; `(make-string n [fill])`: Chez's, behind the count guard, filled with `#\nul` by default.
(define make-string
  (case-lambda
    [(n) (make-string n #\nul)]
    [(n fill) (%guard-count n) (%chez-make-string n fill)]))

(define (string-push text addition)
  (%check-string 'string-push text)
  (cond
    [(char? addition) (string-append text (string addition))]
    [(string? addition) (string-append text addition)]
    [else (%raise-type 'string-push "~s is not a string or a character" addition)]))

(define string-join
  (case-lambda
    [(strings) (string-join strings "")]
    [(strings separator)
     (%check-list 'string-join strings)
     (for-each (lambda (text) (%check-string 'string-join text)) (cons separator strings))
     (%join strings separator)]))


;; Characters.
(define-syntax %char-function
  (syntax-rules ()
    [(_ name label (param) body ...)
     (define name (%builtin got label (param) (%check-char label param) body ...))]))

(%char-function char-digit? "char-digit?" (c) (char<=? #\0 c #\9))
(%char-function char->number "char->number" (c)
  (and (char<=? #\0 c #\9) (- (char->integer c) (char->integer #\0))))

(define (concat-symbols . symbols)
  (for-each (lambda (symbol) (%not-a-symbol 'concat-symbols symbol)) symbols)
  (%chez-string->symbol (apply string-append (%chez-map %chez-symbol->string symbols))))

(define (%not-a-symbol who value)
  (unless (symbol? value) (%not-a who value "symbol")))

;; `string->number`: Chez's, behind the size guard (checks.ss `%guard-number-text`).
(define string->number
  (case-lambda
    [(text) (string->number text 10)]
    [(text radix)
     (%check-string 'string->number text)
     (unless (and (fixnum? radix) (< 1 radix 37))
       (%raise-type 'string->number "~s is not a valid radix" radix))
     (%guard-number-text text radix)
     (%chez-string->number text radix)]))
