;; `(session-info [section] refresh:)`: what this session runs with.
;; The session's facts: {id, cwd, artifact-dir, model, settings, usage,
;; skills-unavailable}, or the one `section` names. `id` and `artifact-dir`
;; are #f when the host gave none; refresh: #t re-reads the usage quotas.
;; Three sections are only read by name: "cell" is the running cell's id;
;; "models" the models backed by the user's credentials that match query:,
;; at most limit:, a list of {provider, id, name, selector, image_input};
;; "effort" the session's thinking level, and with `level` it changes it
;; from the next model call ("off", "minimal", "low", "medium", "high",
;; "xhigh", "max") and returns the effective level, raising unless the user
;; allowed it. "step-budget" is the steps of Scheme computation one cell may
;; take before it is stopped, {limit, used} (`limit` #f for none, `used` the
;; running cell's steps so far); with `steps` it sets the limit for this cell
;; from its next slice and for the session's later cells (0 for none).
;; "name" only sets: with `new-name` it renames this session,
;; or the direct child session-id: gives (a session id, a spawn handle, or a
;; subagent row; never the child's name), and returns the name the host
;; settled on. Names are unique among siblings. "reload" only acts: it
;; re-reads the skills, prompt templates, and `AGENTS.md` context files like
;; the user's /reload and returns the host's report {skillsAdded,
;; skillsRemoved, skills, promptTemplates, contextFiles, systemPromptChanged,
;; diagnostics}. The Scheme source of new or changed
;; skills loads when this cell ends, so their functions are callable from the
;; next cell; the system prompt's skill list follows from the next model call.
(define/kw (session-info [section #f]
                      [value #f]
                      refresh: [refresh #f]
                      query: [query #f]
                      limit: [limit #f]
                      session-id: [session-id #f])
  (let ([part
         (lambda (name)
           (cond
             [(equal? name "id") %session-id]
             [(equal? name "cwd") %session-cwd]
             [(equal? name "artifact-dir") %session-artifact-dir]
             [(equal? name "model") (%host-call "model.info" (%hash))]
             ;; `let*`: the requests go in this order on every engine
             ;; (a call's arguments are evaluated in no set order on Chez).
             [(equal? name "settings")
              (let* ([session (%host-call "settings.session" (%hash))]
                     [host (%host-call "settings.host" (%hash))])
                (%object 'session session 'host host))]
             [(equal? name "usage")
              (let* ([session (%host-call "usage.session" (%hash))]
                     [quotas (%host-call "usage.quotas" (%hash 'refresh refresh))])
                (%object 'session session 'quotas quotas))]
             [(equal? name "skills-unavailable") (%json-decode (%skills-unavailable-json))]
             [(equal? name "cell") (%cell "id")]
             [(equal? name "models")
              (%field (%host-call "rlm.find_models"
                                  (%hash 'query (or query "")
                                        'limit (%integer "session-info" "limit:" (or limit 8))))
                      'models)]
             [(and (equal? name "effort") value)
              (%field (%host-call "model.set_effort" (%hash 'level value)) 'thinkingLevel)]
             [(equal? name "effort") (%field (%host-call "model.info" (%hash)) 'thinkingLevel)]
             [(and (equal? name "step-budget") value)
              (%cell "step-budget" (%integer "session-info" "the step budget" value))]
             [(equal? name "step-budget") (%cell "step-budget")]
             [(equal? name "name")
              (%field (%host-call "rlm.rename"
                                  (%options (%hash 'name value)
                                            'session_id
                                            (and session-id
                                                 (%child-selector "session-info" session-id))))
                      'name)]
             [(equal? name "reload") (%host-call "rlm.reload" (%hash))]
             [else
              (error 'session-info (string-append "unknown section " (to-string name)
                                    "; expected one of id, cwd, artifact-dir, model, settings,"
                                    " usage, skills-unavailable, cell, models, effort, step-budget,"
                                    " name, reload"))]))])
    (cond
      [(and (equal? section "name") (not value))
       (error 'session-info "the name section takes the new name")]
      [(and value (not (member section (list "effort" "step-budget" "name"))))
       (error 'session-info "only the effort, step-budget and name sections take a value")]
      [(and session-id (not (equal? section "name")))
       (error 'session-info "session-id: says whom the name section renames")]
      [(and (or query limit) (not (equal? section "models")))
       (error 'session-info "query: and limit: read the \"models\" section")]
      [section (part section)]
      [else
       (map (lambda (name) (cons (string->symbol name) (part name)))
            (list "id" "cwd" "artifact-dir" "model" "settings" "usage" "skills-unavailable"))])))
