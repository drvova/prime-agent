;; The factory API. Every function sends one request to the session's
;; factory through `%factory` (`factory/bridge.scm`) and returns its reply;
;; a refusal raises with the factory's own sentence. Names starting with % are
;; internal. `(api-help "factory")` is the full guide.

;; Start a run of a stored factory entry, or of the library machine of that
;; name when no entry has the id. Returns at once; the run continues after
;; the cell and the turn end: {run_id, spec_id, name, nodes, max_parallel,
;; started, pending}, plus {machine, machine_path} for a library machine.
;; #:name labels the run in status and the TUI. #:resume continues the
;; paused run it names (its id or a reply that has its 'run_id) instead:
;; {run_id, state, started, pending}.
;;
;; With #:check the first argument is a spec value instead of an id, and the
;; factory's dry run of it is returned; nothing runs. #:check "errors" (or
;; #t, the default form) the validation sentences of a spec in either form, an empty list when it is
;; valid; "canonical" its machine form, every default applied, {run, states,
;; transitions}, raising the joined validation sentences; "compiled" a
;; dag-form spec compiled to machine form, {machine, errors}, the machine
;; void when the dag has errors; "order" the node ids of a dag-form node
;; list in dependency order (input order among ready nodes), raising on a
;; duplicate id, an unknown dependency, or a cycle.
(define (factory-run [spec-id #f] #:name [name #f] #:resume [run #f] #:check [check #f])
  (cond
    [(and check (or run name))
     (error "factory-run: #:check is a dry run of a spec value; it takes no #:resume or #:name")]
    [check
     (cond
       [(or (string? spec-id) (symbol? spec-id))
        (error "factory-run: #:check takes a spec value (a machine or dag hash, or a node list), not a spec id")]
       [(not spec-id) (error "factory-run: #:check needs the spec to check")]
       [(or (equal? check #t) (equal? check "errors")) (%factory "validate" (hash 'spec spec-id))]
       [(equal? check "canonical") (%factory "canonicalize" (hash 'spec spec-id))]
       [(equal? check "compiled") (%factory "compile-dag" (hash 'dag spec-id))]
       [(equal? check "order") (%factory "topological-order" (hash 'nodes spec-id))]
       [else
        (error (string-append "factory-run: #:check is \"errors\", \"canonical\", \"compiled\" or"
                              " \"order\", not " (to-string check)))])]
    [(and run (or spec-id name))
     (error "factory-run: #:resume continues a run; it takes no spec id or #:name")]
    [run
     (%factory "resume"
               (hash 'run_id (cond
                               [(string? run) run]
                               [(and (hash? run) (string? (hash-try-get run 'run_id))) (hash-ref run 'run_id)]
                               [else (error "factory-run: #:resume takes a run id or a hash with its 'run_id")])))]
    [(not spec-id) (error "factory-run: pass the spec id to run, or #:resume run-id")]
    [else (%factory "run" (%factory-with (hash 'spec_id spec-id) 'name name))]))

;; The factory functions `factory-run`, `harness-query`, `harness-put` and
;; `api-help` replaced, kept callable for one release as deprecated aliases
;; (`deprecated/aliases.txt`); the next release deletes them.
(define (factory-check spec #:as [as "errors"])
  (%deprecated "factory-check")
  (factory-run spec #:check as))

(define (factory-help)
  (%deprecated "factory-help")
  (%factory "help" (hash)))

(define (factory-validate spec)
  (%deprecated "factory-validate")
  (factory-run spec #:check "errors"))

(define (factory-canonicalize spec)
  (%deprecated "factory-canonicalize")
  (factory-run spec #:check "canonical"))

(define (factory-compile-dag dag)
  (%deprecated "factory-compile-dag")
  (factory-run dag #:check "compiled"))

(define (factory-topological-order nodes)
  (%deprecated "factory-topological-order")
  (factory-run nodes #:check "order"))

(define (factory-list-machines)
  (%deprecated "factory-list-machines")
  (%factory "list-machines" (hash)))

(define (factory-import-machine path)
  (%deprecated "factory-import-machine")
  (%factory "import-machine" (hash 'path path)))

(define (factory-export-machine target out #:overwrite [overwrite #f])
  (%deprecated "factory-export-machine")
  (%factory "export-machine" (hash 'target target 'out out 'overwrite (if overwrite #t #f))))
