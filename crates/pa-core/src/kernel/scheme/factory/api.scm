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
(define (factory-run [spec-id #f] #:name [name #f] #:resume [run #f])
  (cond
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

;; The factory's dry run of `spec`, by #:as: "errors" (the default) the
;; validation sentences of a spec in either form, an empty list when it is
;; valid; "canonical" its machine form, every default applied, {run, states,
;; transitions}, raising the joined validation sentences; "compiled" a
;; dag-form spec compiled to machine form, {machine, errors}, the machine
;; void when the dag has errors; "order" the node ids of a dag-form node
;; list in dependency order (input order among ready nodes), raising on a
;; duplicate id, an unknown dependency, or a cycle.
(define (factory-check spec #:as [as "errors"])
  (cond
    [(equal? as "errors") (%factory "validate" (hash 'spec spec))]
    [(equal? as "canonical") (%factory "canonicalize" (hash 'spec spec))]
    [(equal? as "compiled") (%factory "compile-dag" (hash 'dag spec))]
    [(equal? as "order") (%factory "topological-order" (hash 'nodes spec))]
    [else
     (error (string-append "factory-check: #:as is \"errors\", \"canonical\", \"compiled\" or"
                           " \"order\", not " (to-string as)))]))
