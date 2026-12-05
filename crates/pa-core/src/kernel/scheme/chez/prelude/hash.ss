;; hash.ss: Steel's immutable hash maps and hash sets (steel-core 0.8.3 src/primitives/hashmaps.rs,
;; hashsets.rs), Steel's `equal?`, and how both print.
;;
;; A hash is a persistent hash array mapped trie: a lookup, an insert and a removal each touch
;; one path of at most seven nodes (thirty bits of the key's hash, five a level, then a
;; collision list), and an update copies only that path, so the map it came from is unchanged
;; and shares the rest. Keys compare as Steel's `equal?` does (`%steel-equal?`): an integer
;; and a float are different keys, a list or a hash is compared by its contents.
;;
;; Order: Steel iterates a hash in an order that changes from engine to engine (the harness
;; sorts printed hashes, diff/canonical.rs). Here a hash iterates in the order its keys were
;; first inserted: every entry carries the number of its first insertion.
;;
;; For later files: `(%hash? value)`, `(%hash-entries map)` (the entries in order, each read
;; with `%hentry-key` and `%hentry-value`), `(%hash-lookup map key)` (the entry or #f),
;; `(%hash-set map key value)` and `%empty-hash`.
;;
;; `equal?` becomes Steel's here, so every later file that calls `equal?` (lists.ss's `member`,
;; `assoc`, `list-contains`) compares as Steel does; Chez's own builtins that compare with
;; equality keep Chez's, which compares a hash by identity.
;;
;; Steel compares a struct, a vector, a hash, a set and a box by content. A struct (define.ss)
;; is known here. A value type a later file defines registers how it compares with
;; `(%equal-extend! predicate view tag)`, as types register with the printer: a value
;; `predicate` accepts is `equal?` to whatever `(view value)` is equal to, and hashes as its
;; view mixed with `tag` (vectors.ss's mutable vector: its elements as a Chez vector, so it is
;; equal to the immutable vector of the same elements, while the two hash apart as Steel's
;; value kinds do, and neither finds the other as a key).

(define %chez-equal? equal?)

;; A key and its value, with the key's hash and the entry's insertion number.
(define-record-type (%hentry %make-hentry %hentry?)
  (fields hash key value seq))

;; A trie node: the slots its bitmap marks, each an entry, a node, or a collision list.
(define-record-type (%hnode %make-hnode %hnode?)
  (fields bitmap slots))

;; Entries whose keys share all thirty bits of their hash.
(define-record-type (%hcoll %make-hcoll %hcoll?)
  (fields hash entries))

;; A Steel hash map: its root node and how many entries it holds.
(define-record-type (%hashmap %make-hashmap %hash?)
  (fields root count))

;; A Steel hash set: a hash map whose values are #t.
(define-record-type (%hashset %make-hashset %hashset?)
  (fields map))

(define %empty-node (%make-hnode 0 (vector)))
(define %empty-hash (%make-hashmap %empty-node 0))

;; The insertion number the next new key gets.
(define %hash-seq 0)

(define (%next-seq!)
  (set! %hash-seq (+ %hash-seq 1))
  %hash-seq)

;; ---------------------------------------------------------------------------------------------
;; Equality and a hash that agrees with it: Chez's `equal?`, extended to the kernel's own records
;; (the hash map and set, `%struct`) and the registered views (`%equal-extend!`).

(define %equal-extensions '())

(define (%equal-extend! predicate view tag)
  (set! %equal-extensions (append %equal-extensions (list (list predicate view tag)))))

;; The registration whose predicate accepts `value`, or #f.
(define (%equal-extension value)
  (find (lambda (extension) ((car extension) value)) %equal-extensions))

(define (%steel-equal? a b)
  (cond
    [(eq? a b) #t]
    [(and (pair? a) (pair? b))
     (let loop ([a a] [b b])
       (cond
         [(and (pair? a) (pair? b))
          (and (%steel-equal? (car a) (car b)) (loop (cdr a) (cdr b)))]
         [else (%steel-equal? a b)]))]
    [(and (vector? a) (vector? b))
     (let ([n (vector-length a)])
       (and (= n (vector-length b))
            (let loop ([i 0])
              (or (= i n)
                  (and (%steel-equal? (vector-ref a i) (vector-ref b i)) (loop (+ i 1)))))))]
    [(and (%hash? a) (%hash? b))
     (and (= (%hashmap-count a) (%hashmap-count b))
          (for-all (lambda (entry)
                     (let ([other (%hash-lookup b (%hentry-key entry))])
                       (and other (%steel-equal? (%hentry-value entry) (%hentry-value other)))))
                   (%hash-entries a)))]
    [(and (%hashset? a) (%hashset? b)) (%steel-equal? (%hashset-map a) (%hashset-map b))]
    [(and (box? a) (box? b)) (%steel-equal? (unbox a) (unbox b))]
    ;; Two structs of one type, field by field (a mutable struct's boxes by their contents).
    [(and (%struct? a) (%struct? b))
     (and (eq? (%struct-type a) (%struct-type b))
          (%steel-equal? (%struct-values a) (%struct-values b)))]
    [(%equal-extension a)
     => (lambda (extension)
          (let ([other (%equal-extension b)])
            (%steel-equal? ((cadr extension) a) (if other ((cadr other) b) b))))]
    [(%equal-extension b) => (lambda (extension) (%steel-equal? a ((cadr extension) b)))]
    [else (%chez-equal? a b)]))

(define (equal? a b) (%steel-equal? a b))

(define %hash-mask #x3FFFFFFF)

(define (%hash-mix h x)
  (bitwise-and (+ (* h 31) x) %hash-mask))

;; Thirty bits that two keys `%steel-equal?` calls equal share.
(define (%key-hash value)
  (cond
    [(symbol? value) (bitwise-and (symbol-hash value) %hash-mask)]
    [(string? value) (bitwise-and (string-hash value) %hash-mask)]
    ;; 0.0 and -0.0 hash alike (they are not `equal?`, which a hash allows).
    [(flonum? value) (%hash-mix 7 (equal-hash (if (= value 0.0) 0.0 value)))]
    [(pair? value)
     (let loop ([value value] [h 17])
       (if (pair? value)
           (loop (cdr value) (%hash-mix h (%key-hash (car value))))
           (%hash-mix h (%key-hash value))))]
    [(vector? value)
     (let ([n (vector-length value)])
       (let loop ([i 0] [h 19])
         (if (= i n) h (loop (+ i 1) (%hash-mix h (%key-hash (vector-ref value i)))))))]
    ;; Order-independent: a sum over the entries.
    [(%hash? value)
     (fold-left (lambda (h entry)
                  (bitwise-and (+ h (%hash-mix (%hentry-hash entry) (%key-hash (%hentry-value entry))))
                               %hash-mask))
                23 (%hash-entries value))]
    [(%hashset? value) (%hash-mix 29 (%key-hash (%hashset-map value)))]
    [(box? value) (%hash-mix 31 (%key-hash (unbox value)))]
    [(%struct? value)
     (%hash-mix (symbol-hash (%struct-type-name (%struct-type value)))
                (%key-hash (%struct-values value)))]
    [(%equal-extension value)
     => (lambda (extension) (%hash-mix (caddr extension) (%key-hash ((cadr extension) value))))]
    [else (bitwise-and (equal-hash value) %hash-mask)]))

;; ---------------------------------------------------------------------------------------------
;; The trie.

(define (%slot-bit h shift)
  (bitwise-arithmetic-shift-left 1 (bitwise-and (bitwise-arithmetic-shift-right h shift) 31)))

(define (%slot-index bitmap bit)
  (bitwise-bit-count (bitwise-and bitmap (- bit 1))))

(define (%vector-insert slots at value)
  (let* ([n (vector-length slots)] [copy (make-vector (+ n 1))])
    (let loop ([i 0])
      (when (< i n)
        (vector-set! copy (if (< i at) i (+ i 1)) (vector-ref slots i))
        (loop (+ i 1))))
    (vector-set! copy at value)
    copy))

(define (%vector-replace slots at value)
  (let ([copy (vector-map (lambda (slot) slot) slots)])
    (vector-set! copy at value)
    copy))

(define (%vector-delete slots at)
  (let* ([n (vector-length slots)] [copy (make-vector (- n 1))])
    (let loop ([i 0])
      (when (< i n)
        (unless (= i at) (vector-set! copy (if (< i at) i (- i 1)) (vector-ref slots i)))
        (loop (+ i 1))))
    copy))

;; The hash a slot holds: an entry's or a collision list's.
(define (%slot-hash slot)
  (if (%hentry? slot) (%hentry-hash slot) (%hcoll-hash slot)))

(define (%node-lookup node h key)
  (let loop ([node node] [shift 0])
    (let ([bit (%slot-bit h shift)] [bitmap (%hnode-bitmap node)])
      (and (not (zero? (bitwise-and bitmap bit)))
           (let ([slot (vector-ref (%hnode-slots node) (%slot-index bitmap bit))])
             (cond
               [(%hentry? slot)
                (and (= (%hentry-hash slot) h) (%steel-equal? (%hentry-key slot) key) slot)]
               [(%hnode? slot) (loop slot (+ shift 5))]
               [else
                (and (= (%hcoll-hash slot) h)
                     (find (lambda (entry) (%steel-equal? (%hentry-key entry) key))
                           (%hcoll-entries slot)))]))))))

;; `node` with `entry` in it, replacing the entry of an equal key.
(define (%node-insert node entry shift)
  (let* ([h (%hentry-hash entry)]
         [bit (%slot-bit h shift)]
         [bitmap (%hnode-bitmap node)]
         [slots (%hnode-slots node)]
         [at (%slot-index bitmap bit)])
    (if (zero? (bitwise-and bitmap bit))
        (%make-hnode (bitwise-ior bitmap bit) (%vector-insert slots at entry))
        (let ([slot (vector-ref slots at)])
          (%make-hnode
            bitmap
            (%vector-replace
              slots at
              (cond
                [(%hnode? slot) (%node-insert slot entry (+ shift 5))]
                [(not (= (%slot-hash slot) h))
                 ;; Two hashes in one slot: a node one level down holds both.
                 (let ([bit (%slot-bit (%slot-hash slot) (+ shift 5))])
                   (%node-insert (%make-hnode bit (vector slot)) entry (+ shift 5)))]
                [(%hentry? slot)
                 (if (%steel-equal? (%hentry-key slot) (%hentry-key entry))
                     entry
                     (%make-hcoll h (list slot entry)))]
                [else
                 (%make-hcoll
                   h
                   (let loop ([entries (%hcoll-entries slot)])
                     (cond
                       [(null? entries) (list entry)]
                       [(%steel-equal? (%hentry-key (car entries)) (%hentry-key entry))
                        (cons entry (cdr entries))]
                       [else (cons (car entries) (loop (cdr entries)))])))])))))))

;; `node` without the entry of `key`, which it holds; #f when nothing is left.
(define (%node-remove node h key shift)
  (let* ([bit (%slot-bit h shift)]
         [bitmap (%hnode-bitmap node)]
         [slots (%hnode-slots node)]
         [at (%slot-index bitmap bit)]
         [slot (vector-ref slots at)]
         [rest (cond
                 [(%hentry? slot) #f]
                 [(%hnode? slot)
                  (let ([child (%node-remove slot h key (+ shift 5))])
                    ;; A child left with one entry or collision list holds it here instead.
                    (if (and child (= (vector-length (%hnode-slots child)) 1)
                             (not (%hnode? (vector-ref (%hnode-slots child) 0))))
                        (vector-ref (%hnode-slots child) 0)
                        child))]
                 [else
                  (let ([entries (remp (lambda (entry) (%steel-equal? (%hentry-key entry) key))
                                       (%hcoll-entries slot))])
                    (if (null? (cdr entries)) (car entries) (%make-hcoll h entries)))])])
    (cond
      [rest (%make-hnode bitmap (%vector-replace slots at rest))]
      [(= bitmap bit) #f]
      [else (%make-hnode (bitwise-xor bitmap bit) (%vector-delete slots at))])))

(define (%node-entries node acc)
  (vector-for-each
    (lambda (slot)
      (cond
        [(%hentry? slot) (set! acc (cons slot acc))]
        [(%hnode? slot) (set! acc (%node-entries slot acc))]
        [else (set! acc (append (%hcoll-entries slot) acc))]))
    (%hnode-slots node))
  acc)

;; ---------------------------------------------------------------------------------------------
;; Maps.

(define (%hash-lookup table key)
  (%node-lookup (%hashmap-root table) (%key-hash key) key))

;; The entries in the order their keys were first inserted.
(define (%hash-entries table)
  (list-sort (lambda (a b) (< (%hentry-seq a) (%hentry-seq b)))
             (%node-entries (%hashmap-root table) '())))

(define (%hash-set table key value)
  (let* ([h (%key-hash key)]
         [old (%node-lookup (%hashmap-root table) h key)])
    (%make-hashmap
      (%node-insert (%hashmap-root table)
                    (%make-hentry h key value (if old (%hentry-seq old) (%next-seq!)))
                    0)
      (if old (%hashmap-count table) (+ (%hashmap-count table) 1)))))

(define (%hash-delete table key)
  (let ([h (%key-hash key)])
    (if (%node-lookup (%hashmap-root table) h key)
        (%make-hashmap (or (%node-remove (%hashmap-root table) h key 0) %empty-node)
                       (- (%hashmap-count table) 1))
        table)))

;; A hash's key or value as its printed entry shows it: a symbol or list quoted (print.ss's
;; 'debug mode).
(define (%hash-debug value recur)
  (recur value 'debug))

;; Rust's `{:#?}` nests an entry's lines one indentation deeper.
(define (%indent text)
  (call-with-string-output-port
    (lambda (port)
      (string-for-each
        (lambda (c)
          (put-char port c)
          (when (char=? c #\newline) (put-string port "    ")))
        text))))

(define (%hash-printer table mode recur)
  (let ([entries (%hash-entries table)])
    (if (eq? mode 'display)
        (string-append
          "#hash("
          (%join (map (lambda (entry)
                        (string-append "(" (recur (%hentry-key entry) 'display) " . "
                                       (recur (%hentry-value entry) 'display) ")"))
                      entries)
                 " ")
          ")")
        (if (null? entries)
            "#<hashmap {}>"
            (apply string-append
                   "#<hashmap {\n"
                   (append
                     (map (lambda (entry)
                            (string-append
                              "    "
                              (%indent (string-append (%hash-debug (%hentry-key entry) recur) ": "
                                                      (%hash-debug (%hentry-value entry) recur)))
                              ",\n"))
                          entries)
                     (list "}>")))))))

;; The hash as Rust's `{:?}` shows it inside an error: `{'a: 1, 'b: 2}`.
(define (%hash-inline table)
  (string-append
    "{"
    (%join (map (lambda (entry)
                  (string-append (%hash-debug (%hentry-key entry) %print-at-top) ": "
                                 (%hash-debug (%hentry-value entry) %print-at-top)))
                (%hash-entries table))
           ", ")
    "}"))

(define (%print-at-top value mode) (%print value mode))

(define (%join texts separator)
  (if (null? texts)
      ""
      (apply string-append
             (car texts)
             (let loop ([texts (cdr texts)])
               (if (null? texts) '() (cons separator (cons (car texts) (loop (cdr texts)))))))))

(%printer-extend! %hash? %hash-printer)

(define (%hashset-printer set mode recur)
  (let ([keys (map %hentry-key (%hash-entries (%hashset-map set)))])
    (if (eq? mode 'display)
        (if (null? keys)
            "(set)"
            (string-append "(set " (%join (map (lambda (key) (recur key 'display)) keys) " ") ")"))
        ;; Rust's `{:?}` of the set's `Gc`.
        (string-append "#<hashset Gc({"
                       (%join (map (lambda (key) (%hash-debug key recur)) keys) ", ")
                       "})>"))))

(%printer-extend! %hashset? %hashset-printer)

;; ---------------------------------------------------------------------------------------------
;; Steel's hash builtins.

(define (%not-a-hash who value)
  (%raise-type who "~s is not a hash map" value))

(define (%expects-a-hash who value)
  (%not-a-hash who value))

(define-syntax %with-hash
  (syntax-rules ()
    [(_ who table body ...)
     (if (%hash? table) (begin body ...) (%not-a-hash who table))]))

(define (hash . arguments)
  (let loop ([arguments arguments] [table %empty-hash])
    (cond
      [(null? arguments) table]
      [(null? (cdr arguments))
       (%raise-type 'hash "~s has no value after it" (car arguments))]
      [else (loop (cddr arguments) (%hash-set table (car arguments) (cadr arguments)))])))

(define (hash? value) (%hash? value))

;; For one release the readers below also read an alist, the kernel API's maps (json.ss: a
;; non-empty list of pairs keyed by symbols or strings, or '()), as `assoc` reads it, with a
;; notice naming what to write instead the first time each is taken (define.ss
;; `%semantics-notice`). A hash a cell builds reads as before.
(define (%alist-read? who table)
  (and (not (%hash? table))
       (or (null? table) (%json-object? table))
       (begin (#{%semantics-notice pa-kernel-%semantics-notice} 'alist who) #t)))

(define (%alist-entry table key)
  (find (lambda (entry) (%steel-equal? (car entry) key)) table))

(define (hash-ref table key)
  (if (%alist-read? 'hash-ref table)
      (let ([entry (%alist-entry table key)])
        (if entry
            (cdr entry)
            (%raise-generic 'hash-ref "key ~s not found in ~s" key table)))
      (%with-hash 'hash-ref table
        (let ([entry (%hash-lookup table key)])
          (if entry
              (%hentry-value entry)
              (%raise-generic 'hash-ref "key ~s not found in ~a" key (%hash-inline table)))))))

(define hash-get hash-ref)

(define (hash-try-get table key)
  (if (%alist-read? 'hash-try-get table)
      (let ([entry (%alist-entry table key)]) (if entry (cdr entry) #f))
      (%with-hash 'hash-try-get table
        (let ([entry (%hash-lookup table key)])
          (if entry (%hentry-value entry) #f)))))

(define (hash-contains? table key)
  (if (%alist-read? 'hash-contains? table)
      (and (%alist-entry table key) #t)
      (%with-hash 'hash-contains? table (and (%hash-lookup table key) #t))))

(define (hash-length table)
  (if (%alist-read? 'hash-length table)
      (length table)
      (%with-hash 'hash-length table (%hashmap-count table))))

(define (hash-empty? table)
  (%with-hash 'hash-empty? table (zero? (%hashmap-count table))))

(define (hash-insert table key value)
  (if (%hash? table) (%hash-set table key value) (%expects-a-hash 'hash-insert table)))

(define (hash-remove table key)
  (if (%hash? table) (%hash-delete table key) (%expects-a-hash 'hash-remove table)))

(define (hash-clear table)
  (if (%hash? table)
      %empty-hash
      (%not-a-hash 'hash-clear table)))

;; The union keeps the left map's value for a key both hold.
(define (hash-union left right)
  (if (and (%hash? left) (%hash? right))
      (fold-left (lambda (table entry)
                   (if (%hash-lookup table (%hentry-key entry))
                       table
                       (%hash-set table (%hentry-key entry) (%hentry-value entry))))
                 left (%hash-entries right))
      (%not-a-hash 'hash-union (if (%hash? left) right left))))

(define (hash->list table)
  (if (%alist-read? 'hash->list table)
      (map (lambda (entry) (cons (car entry) (cdr entry))) table)
      (%with-hash 'hash->list table
        (map (lambda (entry) (cons (%hentry-key entry) (%hentry-value entry))) (%hash-entries table)))))

(define (hash->vector table)
  (%with-hash 'hash->vector table (list->vector (hash->list table))))

(define (hash-keys->list table)
  (if (%alist-read? 'hash-keys->list table)
      (map car table)
      (%with-hash 'hash-keys->list table (map %hentry-key (%hash-entries table)))))

(define (hash-keys->vector table)
  (%with-hash 'hash-keys->vector table (list->vector (map %hentry-key (%hash-entries table)))))

(define (hash-values->list table)
  (if (%alist-read? 'hash-values->list table)
      (map cdr table)
      (%with-hash 'hash-values->list table (map %hentry-value (%hash-entries table)))))

(define (hash-values->vector table)
  (%with-hash 'hash-values->vector table (list->vector (map %hentry-value (%hash-entries table)))))

;; Not Steel's number (its SipHash of its own value layout): one that equal values share.
(define (hash-code value) (%key-hash value))

;; ---------------------------------------------------------------------------------------------
;; Sets.

(define (%not-a-set who value)
  (%raise-type who "~s is not a hash set" value))

(define-syntax %with-set
  (syntax-rules ()
    [(_ who set body ...)
     (if (%hashset? set) (begin body ...) (%not-a-set who set))]))

(define (%set-keys set) (map %hentry-key (%hash-entries (%hashset-map set))))

(define (%set-of keys)
  (%make-hashset (fold-left (lambda (table key) (%hash-set table key #t)) %empty-hash keys)))

(define (hashset . keys) (%set-of keys))

(define (set? value) (%hashset? value))

(define (hashset-length set)
  (%with-set 'hashset-length set (%hashmap-count (%hashset-map set))))

(define (hashset-contains? set key)
  (%with-set 'hashset-contains? set (and (%hash-lookup (%hashset-map set) key) #t)))

(define (hashset-insert set key)
  (if (%hashset? set)
      (%make-hashset (%hash-set (%hashset-map set) key #t))
      (%not-a-set 'hashset-insert set)))

(define (hashset->list set)
  (%with-set 'hashset->list set (%set-keys set)))

(define (hashset->immutable-vector set)
  (%with-set 'hashset->immutable-vector set (list->vector (%set-keys set))))

(define (hashset->vector set)
  (if (%hashset? set)
      (list->vector (%set-keys set))
      (%not-a-set 'hashset->vector set)))

(define (hashset-clear set)
  (if (%hashset? set)
      (%make-hashset %empty-hash)
      (%not-a-set 'hashset-clear set)))

(define (%set-has? set key) (and (%hash-lookup (%hashset-map set) key) #t))

(define (hashset-subset? left right)
  (%with-set 'hashset-subset? left
    (%with-set 'hashset-subset? right
      (for-all (lambda (key) (%set-has? right key)) (%set-keys left)))))

(define (hashset-union left right)
  (%with-set 'hashset-union left
    (%with-set 'hashset-union right
      (%set-of (append (%set-keys left) (%set-keys right))))))

(define (hashset-intersection left right)
  (%with-set 'hashset-intersection left
    (%with-set 'hashset-intersection right
      (%set-of (filter (lambda (key) (%set-has? right key)) (%set-keys left))))))

;; Steel's `difference` is im's, which is the symmetric difference.
(define (hashset-difference left right)
  (%with-set 'hashset-difference left
    (%with-set 'hashset-difference right
      (%set-of (append (filter (lambda (key) (not (%set-has? right key))) (%set-keys left))
                       (filter (lambda (key) (not (%set-has? left key))) (%set-keys right)))))))

(define (list->hashset keys)
  (if (list? keys)
      (%set-of keys)
      (%raise-type 'list->hashset "~s is not a proper list" keys)))
