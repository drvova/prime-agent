# logic: relational search with miniKanren

miniKanren in the kernel, for constraint problems a cell can state as relations: versions that satisfy a set of constraints, inputs that meet a condition, every valid configuration. A goal is a value; a run searches it and returns the answers as a list. Terms are any data: lists and pairs are unified part by part, anything else by `equal?`. These are functions, not miniKanren's macros: a new logic variable is a parameter of a lambda, `(mk-fresh (lambda (x y) ...))`, never `(fresh (x y) ...)`, and wherever a goal is expected a list of goals means all of them.

- `(mk-== u v)`: the goal that holds when `u` and `v` unify
- `(mk-=/= u v)`: the goal that holds when `u` and `v` never unify, now or after later bindings
- `(mk-fresh function)`: the goal `function` returns (a goal or a list of goals) for new logic variables, one per parameter: `(mk-fresh (lambda (head tail) (mk-conso head tail l)))`. The body runs only when the search reaches it, so a relation may call itself inside `mk-fresh`
- `(mk-conde clauses)`: the goal that holds when any clause does; `clauses` is one list, each clause a goal or a list of goals. Its branches are searched fairly, so one endless branch does not starve the others
- `(mk-run count function)`: at most `count` answers of the goal `function` returns for its parameters, the query variables: with one parameter each answer is its value, with several the list of their values. An unbound variable shows as `_.0`, `_.1`, ... in order, and a disequality left on the answer's variables shows after it as `(value (=/= ((_.0 1))))`
- `(mk-run* function)`: every answer, as `mk-run`; it does not return while the search finds more, so prefer `mk-run` with a count when the answers may be endless
- `(mk-conso head tail pair)`: `pair` is `(cons head tail)`
- `(mk-appendo front back whole)`: `whole` is `front` followed by `back`
- `(mk-membero item items)`: `item` is an element of the list `items`

A relation is a function that returns a goal:

```scheme
(define edges '((a b) (b c) (c d)))
(define (path-o from to)
  (mk-conde
    (list (mk-membero (list from to) edges)
          (mk-fresh (lambda (via) (list (mk-membero (list from via) edges) (path-o via to)))))))
(mk-run* (lambda (to) (path-o 'a to)))
;; => (b c d)
```

Worked example: three people own a cat, a dog and a fish, one each; Alice does not own the cat and Bob owns the dog.

```scheme
(define pets '(cat dog fish))
(mk-run* (lambda (alice bob carol)
  (list (mk-membero alice pets) (mk-membero bob pets) (mk-membero carol pets)
        (mk-=/= alice bob) (mk-=/= alice carol) (mk-=/= bob carol)
        (mk-=/= alice 'cat) (mk-== bob 'dog))))
;; => ((fish dog cat))
```

Run backwards: `(mk-run* (lambda (front back) (mk-appendo front back '(1 2 3))))` gives `((() (1 2 3)) ((1) (2 3)) ((1 2) (3)) ((1 2 3) ()))`, and `(mk-run 2 (lambda (q) (mk-membero 'a q)))` gives the first two lists that contain `a`, `((a . _.0) (_.0 . (a . _.1)))` (Steel writes a pair whose tail is not a list as `(head . tail)`, nested).

A search is ordinary Scheme in its cell: one that does not end is stopped with the cell (its time limit, or an interrupt), and its answers count toward the kernel's memory like any value. There is no arithmetic on logic variables: enumerate a finite domain with `mk-membero` and constrain it, or bind a variable first and test the value in Scheme outside the run.
