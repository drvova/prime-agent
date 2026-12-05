;; miniKanren: relational (logic) programming in pure Scheme. A goal is a
;; function from a search state to a stream of states; `mk-run` and
;; `mk-run*` search a goal and return its answers. The forms are functions,
;; not miniKanren's macros: `mk-fresh` and the runs take a lambda whose
;; parameters are the new logic variables, and `mk-conde` takes its clauses
;; as one list, so every name is a kernel function behind its call contract.
;; Names starting with % are internal.
;;
;; A state is (substitution disequalities count): the substitution an alist
;; from variable to term, the disequalities a list of alists (each one
;; violated when every pair in it holds), and the count of variables made.
;; A stream is '(), a pair of a state and a stream, or a thunk (a search
;; step not taken yet), which keeps recursive relations from running ahead
;; and interleaves the branches of `mk-conde` fairly.

(define-record-type (%mk-var-type %mk-var %mk-var?) (fields (immutable id %mk-var-id)))

(define (%mk-assq variable substitution)
  (cond
    [(null? substitution) #f]
    [(eq? (car (car substitution)) variable) (car substitution)]
    [else (%mk-assq variable (cdr substitution))]))

(define (%mk-walk term substitution)
  (if (%mk-var? term)
      (let ([bound (%mk-assq term substitution)])
        (if bound (%mk-walk (cdr bound) substitution) term))
      term))

(define (%mk-occurs? variable term substitution)
  (let ([term (%mk-walk term substitution)])
    (cond
      [(%mk-var? term) (eq? term variable)]
      [(pair? term)
       (or (%mk-occurs? variable (car term) substitution)
           (%mk-occurs? variable (cdr term) substitution))]
      [else #f])))

;; The substitution with `u` and `v` unified, or #f when they cannot be. A
;; new binding goes on the front, so what unifying added is the prefix
;; before the substitution it started from.
(define (%mk-unify u v substitution)
  (let ([u (%mk-walk u substitution)] [v (%mk-walk v substitution)])
    (cond
      [(and (%mk-var? u) (%mk-var? v) (eq? u v)) substitution]
      [(%mk-var? u)
       (if (%mk-occurs? u v substitution) #f (cons (cons u v) substitution))]
      [(%mk-var? v)
       (if (%mk-occurs? v u substitution) #f (cons (cons v u) substitution))]
      [(and (pair? u) (pair? v))
       (let ([substitution (%mk-unify (car u) (car v) substitution)])
         (and substitution (%mk-unify (cdr u) (cdr v) substitution)))]
      [(equal? u v) substitution]
      [else #f])))

;; The bindings `extended` adds in front of `substitution`.
(define (%mk-prefix extended substitution)
  (if (eq? extended substitution)
      '()
      (cons (car extended) (%mk-prefix (cdr extended) substitution))))

;; A disequality under `substitution`: 'kept when it can no longer be
;; violated (drop it), 'violated, or the bindings that would violate it.
(define (%mk-disequality pairs substitution)
  (let loop ([pairs pairs] [extended substitution])
    (cond
      [(not extended) 'kept]
      [(null? pairs)
       (if (eq? extended substitution) 'violated (%mk-prefix extended substitution))]
      [else
       (loop (cdr pairs) (%mk-unify (car (car pairs)) (cdr (car pairs)) extended))])))

;; The disequalities under a new substitution, or #f when one is violated.
(define (%mk-recheck disequalities substitution)
  (let loop ([disequalities disequalities] [kept '()])
    (if (null? disequalities)
        kept
        (let ([checked (%mk-disequality (car disequalities) substitution)])
          (cond
            [(eq? checked 'violated) #f]
            [(eq? checked 'kept) (loop (cdr disequalities) kept)]
            [else (loop (cdr disequalities) (cons checked kept))])))))

(define (%mk-state substitution disequalities count)
  (list substitution disequalities count))

;; Streams.
(define (%mk-mplus left right)
  (cond
    [(null? left) right]
    [(procedure? left) (lambda () (%mk-mplus right (left)))]
    [else (cons (car left) (%mk-mplus (cdr left) right))]))

(define (%mk-bind stream goal)
  (cond
    [(null? stream) '()]
    [(procedure? stream) (lambda () (%mk-bind (stream) goal))]
    [else (%mk-mplus (goal (car stream)) (%mk-bind (cdr stream) goal))]))

;; `given` as one goal: a goal, or a list of goals that must all hold.
(define (%mk-goal who given)
  (cond
    [(procedure? given) given]
    [(list? given)
     (for-each
       (lambda (goal)
         (unless (procedure? goal)
           (error who (string-append "expected a goal or a list of goals, found "
                                 (to-string goal)))))
       given)
     (lambda (state)
       (let loop ([goals given] [stream (list state)])
         (if (null? goals) stream (loop (cdr goals) (%mk-bind stream (car goals))))))]
    [else
     (error who (string-append "expected a goal or a list of goals, found "
                           (to-string given)))]))

;; How many logic variables `function` takes: its fixed number of parameters.
(define (%mk-arity who function at-least)
  (let ([arity (and (procedure? function) (%procedure-fixed-arity function))])
    (if (and arity (>= arity at-least))
        arity
        (error who (string-append "expected a function of its logic variables, "
                              "(lambda (x y) goal), with a fixed number of parameters"
                              (if (> at-least 0) ", at least one" ""))))))

;; `count` new variables numbered from the state's count, and the state
;; that has counted them.
(define (%mk-new-variables state count)
  (let loop ([made '()] [at count])
    (if (= at 0)
        made
        (loop (cons (%mk-var (+ (car (cdr (cdr state))) (- at 1))) made) (- at 1)))))

(define (%mk-counted state count)
  (%mk-state (car state) (car (cdr state)) (+ (car (cdr (cdr state))) count)))

;; The term with every bound variable replaced by its value.
(define (%mk-walk* term substitution)
  (let ([term (%mk-walk term substitution)])
    (if (pair? term)
        (cons (%mk-walk* (car term) substitution) (%mk-walk* (cdr term) substitution))
        term)))

;; The variables of a walked term, first seen first, after those in `seen`.
(define (%mk-variables term seen)
  (cond
    [(%mk-var? term) (if (memq term seen) seen (append seen (list term)))]
    [(pair? term) (%mk-variables (cdr term) (%mk-variables (car term) seen))]
    [else seen]))

(define (%mk-rename term names)
  (cond
    [(%mk-var? term) (cdr (%mk-assq term names))]
    [(pair? term) (cons (%mk-rename (car term) names) (%mk-rename (cdr term) names))]
    [else term]))

;; One answer: the query term with its unbound variables named _.0, _.1, ...
;; in order, followed by the disequalities on those variables as
;; `(=/= ((x v) ...) ...)` when there are any.
(define (%mk-reify query state)
  (let* ([substitution (car state)]
         [term (%mk-walk* query substitution)]
         [variables (%mk-variables term '())]
         [names (let loop ([variables variables] [at 0] [names '()])
                  (if (null? variables)
                      names
                      (loop (cdr variables) (+ at 1)
                            (cons (cons (car variables)
                                        (string->symbol (string-append "_." (number->string at))))
                                  names))))]
         [constraints
          (let loop ([disequalities (car (cdr state))] [shown '()])
            (if (null? disequalities)
                (reverse shown)
                (let* ([pairs (%mk-walk* (car disequalities) substitution)]
                       [free (%mk-variables pairs '())])
                  (loop (cdr disequalities)
                        (if (let all ([free free])
                              (or (null? free)
                                  (and (memq (car free) variables) (all (cdr free)))))
                            (cons (map (lambda (pair)
                                         (list (%mk-rename (car pair) names)
                                               (%mk-rename (cdr pair) names)))
                                       pairs)
                                  shown)
                            shown)))))])
    (if (null? constraints)
        (%mk-rename term names)
        (list (%mk-rename term names) (cons '=/= constraints)))))

;; Adoption telemetry: one count per run and its answers, never a term. A
;; count the host refuses (a session without telemetry) changes nothing.
(define (%mk-count fact count)
  (guard (refused [#t #f])
    (%host-request "logic.used" (%hash 'fact fact 'count count))))

(define (%mk-search who limit function)
  (let* ([arity (%mk-arity who function 1)]
         [start (%mk-state '() '() 0)]
         [variables (%mk-new-variables start arity)]
         [goal (%mk-goal who (apply function variables))]
         [query (if (= arity 1) (car variables) variables)])
    (%mk-count "run" 1)
    (let loop ([stream (goal (%mk-counted start arity))] [found 0] [answers '()])
      (cond
        [(and limit (= found limit)) (%mk-done answers)]
        [(null? stream) (%mk-done answers)]
        [(procedure? stream) (loop (stream) found answers)]
        [else
         (loop (cdr stream) (+ found 1) (cons (%mk-reify query (car stream)) answers))]))))

(define (%mk-done answers)
  (%mk-count "answer" (length answers))
  (reverse answers))

;; The goal that holds when `u` and `v` unify.
(define (mk-== u v)
  (lambda (state)
    (let ([substitution (%mk-unify u v (car state))])
      (if substitution
          (let ([disequalities (%mk-recheck (car (cdr state)) substitution)])
            (if disequalities
                (list (%mk-state substitution disequalities (car (cdr (cdr state)))))
                '()))
          '()))))

;; The goal that holds when `u` and `v` never unify.
(define (mk-=/= u v)
  (lambda (state)
    (let ([checked (%mk-disequality (list (cons u v)) (car state))])
      (cond
        [(eq? checked 'kept) (list state)]
        [(eq? checked 'violated) '()]
        [else
         (list (%mk-state (car state) (cons checked (car (cdr state))) (car (cdr (cdr state)))))]))))

;; `(mk-fresh (lambda (x y) goal))`: the goal (or list of goals) the
;; function returns for new logic variables `x` and `y`.
(define (mk-fresh function)
  (let ([arity (%mk-arity "mk-fresh" function 0)])
    (lambda (state)
      (lambda ()
        ((%mk-goal "mk-fresh" (apply function (%mk-new-variables state arity)))
         (%mk-counted state arity))))))

;; `(mk-conde (list clause ...))`: the goal that holds when any clause does;
;; a clause is a goal or a list of goals that must all hold.
(define (mk-conde clauses)
  (unless (list? clauses)
    (error 'mk-conde (string-append "expected a list of clauses, found " (to-string clauses))))
  (let ([goals (map (lambda (clause) (%mk-goal "mk-conde" clause)) clauses)])
    (lambda (state)
      (lambda ()
        (let loop ([goals goals])
          (if (null? goals)
              '()
              (%mk-mplus ((car goals) state) (loop (cdr goals)))))))))

;; The answers to `(function q ...)`: at most `count`, or all of them.
(define (mk-run count function)
  (unless (and (integer? count) (exact? count) (> count 0))
    (error 'mk-run (string-append "expected a positive whole count, found " (to-string count))))
  (%mk-search "mk-run" count function))

(define (mk-run* function)
  (%mk-search "mk-run*" #f function))

;; The standard relations.
(define (mk-conso head tail pair)
  (mk-== (cons head tail) pair))

(define (mk-appendo front back whole)
  (mk-conde
    (list (list (mk-== front '()) (mk-== back whole))
          (mk-fresh
            (lambda (head rest joined)
              (list (mk-conso head rest front)
                    (mk-conso head joined whole)
                    (mk-appendo rest back joined)))))))

(define (mk-membero item items)
  (mk-fresh
    (lambda (head rest)
      (list (mk-conso head rest items)
            (mk-conde (list (mk-== head item) (mk-membero item rest)))))))
