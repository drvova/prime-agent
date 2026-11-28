;; The continual harness store: memories, prompt notes, skills, subagent
;; specs, factories, and refinement events that outlive the turn. Entries go
;; to this session's store unless #:global #t selects the cross-session one;
;; a name written "global:<name>" or "local:<name>", as the overview shows
;; it, is accepted as is. An entry is {id, kind, title, content, path, scope,
;; reference, arguments, metadata, source, created_at, updated_at, version};
;; version starts at 1 and grows with every update. Everything raises while
;; the user has harness refinements turned off in /settings.

(define (%harness who verb payload)
  (%kernel-reply (%harness-call (string-append verb ":" who) (value->jsexpr-string payload))))

;; The `arguments` of a factory entry: its spec under 'dag or 'machine,
;; exactly one of them, or `arguments` itself when neither was given.
(define (%harness-arguments who arguments dag machine)
  (cond
    [(and dag machine) (error (string-append who ": pass either #:dag or #:machine, not both"))]
    [(and arguments (or dag machine))
     (error (string-append who ": #:dag and #:machine are a factory's arguments; pass them alone"))]
    [machine (hash 'machine machine)]
    [dag (hash 'dag dag)]
    [else arguments]))

;; The machine library's half of a factory entry: #:import stores the
;; MACHINE.md at a path in the personal machine library, #:export writes the
;; factory entry, run or library machine `name` as MACHINE.md at a path.
;; Either takes the machine from its file or its source, so `content` is ""
;; and no other option applies.
(define (%harness-machine-file kind name content import export overwrite others)
  (cond
    [(and import export) (error "harness-put: pass either #:import or #:export, not both")]
    [(not (equal? kind "factory"))
     (error "harness-put: #:import and #:export are a factory entry's machine file")]
    [(not (equal? content ""))
     (error "harness-put: the machine comes from its file; its content is the empty string")]
    [(pair? (filter (lambda (given) given) others))
     (error "harness-put: #:import and #:export take no other option but #:overwrite")]
    [(and overwrite import) (error "harness-put: #:overwrite applies to #:export only")]
    [import (%factory "import-machine" (hash 'path import 'name name))]
    [else
     (%factory "export-machine" (hash 'target name 'out export 'overwrite (if overwrite #t #f)))]))

;; Record one refinement pass in the store's refinements:
;; {id, trigger, changes, evidence, outcome, created_at}. `id` is #f for a
;; new id.
(define (%harness-refinement who id trigger changes evidence outcome global)
  (%harness who
            "record-refinement"
            (%options (hash 'trigger trigger
                            'changes changes
                            'evidence (or evidence "")
                            'outcome (or outcome "")
                            'global (if global #t #f))
                      'id id)))

;; Create or update the entry `name` of `kind` ("memory", "prompt",
;; "skill", "subagent", or "factory"); the entry. A new entry is titled
;; `name` unless #:title says otherwise, and filed under #:path ("policy"
;; for a prompt note, "general" otherwise); an update keeps every field it
;; omits. A skill entry describes a Scheme function of an installed skill:
;; its first write needs #:reference, a hash with 'type "scheme", 'skill,
;; and a 'callable or 'call_pattern. A factory entry is a state machine
;; `factory-run` runs by its name: its first write needs #:machine or
;; #:dag, validated first, and it is refused while the factory is disabled.
;; A factory's machine file goes to or from the machine library with
;; #:import path or #:export out (#:overwrite #t replaces a file there):
;; {name, path, created} or {name, path, source}. Kind "refinement" records
;; one refinement pass instead, with `name` its id (#f for a new one) and
;; `content` "": #:trigger says what caused it, #:changes is one string or a
;; list of them, #:evidence and #:outcome are optional strings, and the
;; reply is {id, trigger, changes, evidence, outcome, created_at}.
(define (harness-put kind name content
                     #:title [title #f]
                     #:path [path #f]
                     #:reference [reference #f]
                     #:arguments [arguments #f]
                     #:dag [dag #f]
                     #:machine [machine #f]
                     #:metadata [metadata #f]
                     #:global [global #f]
                     #:import [import #f]
                     #:export [export #f]
                     #:overwrite [overwrite #f]
                     #:trigger [trigger #f]
                     #:changes [changes #f]
                     #:evidence [evidence #f]
                     #:outcome [outcome #f])
  (cond
    [(equal? kind "refinement")
     (cond
       [(not (equal? content ""))
        (error "harness-put: a refinement is its #:trigger and #:changes; its content is the empty string")]
       [(pair? (filter (lambda (given) given)
                       (list title path reference arguments dag machine metadata import export overwrite)))
        (error "harness-put: a refinement takes #:trigger, #:changes, #:evidence, #:outcome and #:global only")]
       [else (%harness-refinement "harness-put" name trigger changes evidence outcome global)])]
    [(or trigger changes evidence outcome)
     (%raise "harness-put: #:trigger, #:changes, #:evidence and #:outcome record a refinement; pass the kind \"refinement\"")]
    [(or import export)
     (%harness-machine-file kind name content import export overwrite
                            (list title path reference arguments dag machine metadata global))]
    [overwrite (error "harness-put: #:overwrite applies to #:export only")]
    [else
     (%harness "harness-put"
               "write"
               (%options (hash 'kind kind 'id name 'content content 'global (if global #t #f))
                         'title title
                         'path path
                         'reference reference
                         'arguments (%harness-arguments "harness-put" arguments dag machine)
                         'metadata metadata))]))

;; Delete the entry `name` of `kind`; whether it existed. Allowed while the
;; factory is disabled: clearing a stale entry is not authoring.
(define (harness-delete kind name #:global [global #f])
  (%harness "harness-delete" "delete" (hash 'kind kind 'id name 'global (if global #t #f))))

;; Read one store. With `query`, entries ranked by how well they match its
;; words (title, content, path, and id; rare words count more), best first,
;; at most #:limit (default 10), #:kind narrowing to one kind. Without it,
;; #:view picks: "overview" (the default: a readable summary with each
;; kind's count and first #:limit entries, default 20, and the last
;; refinements), "state" (the store in full, {scope, file_path, entries,
;; refinements}; #:state-dir reads another agent's), "reuse" (how each
;; installed skill and global entry has been reused), or "machines" (the
;; factory machine library's usable machines, seeds and imported MACHINE.md
;; files, sorted by name: {name, description, version, author, source,
;; path}). "reuse" and "machines" are answered while harness refinements
;; are off.
(define (harness-query [query #f]
                       #:view [view #f]
                       #:kind [kind #f]
                       #:limit [limit #f]
                       #:state-dir [state-dir #f]
                       #:global [global #f])
  (let ([view (or view (if query "search" "overview"))]
        [global (if global #t #f)])
    (when (and query (not (equal? view "search")))
      (error "harness-query: a query searches; it takes no #:view"))
    (when (and kind (not (equal? view "search")))
      (error "harness-query: #:kind narrows a search; pass a query"))
    (when (and state-dir (not (equal? view "state")))
      (error "harness-query: #:state-dir reads another store in full; pass #:view \"state\""))
    (cond
      [(equal? view "search")
       (unless (string? query)
         (error "harness-query: #:view \"search\" needs a query"))
       (%harness "harness-query"
                 "search"
                 (%options (hash 'query query
                                 'limit (%integer "harness-query" "#:limit" (or limit 10))
                                 'global global)
                           'kind kind))]
      [(equal? view "overview")
       (%harness "harness-query"
                 "overview"
                 (hash 'max_entries_per_kind (%integer "harness-query" "#:limit" (or limit 20))
                       'global global))]
      [(equal? view "state")
       (%harness "harness-query" "state" (%options (hash 'global global) 'state_dir state-dir))]
      [(equal? view "reuse") (%reuse-report)]
      [(equal? view "machines")
       (when (or limit global)
         (error "harness-query: #:view \"machines\" lists the whole library; it takes no #:limit or #:global"))
       (%factory "list-machines" (hash))]
      [else
       (error (string-append "harness-query: unknown #:view " (to-string view)
                             "; expected \"overview\", \"state\", \"reuse\", \"machines\", or a query"))])))

;; The refinement record `harness-put "refinement"` absorbed, kept callable
;; for one release as a deprecated alias (`deprecated/aliases.txt`); the next
;; release deletes it.
(define (refine-record trigger changes
                       #:evidence [evidence ""] #:outcome [outcome ""]
                       #:id [id #f] #:global [global #f])
  (%deprecated "refine-record")
  (%harness-refinement "refine-record" id trigger changes evidence outcome global))
