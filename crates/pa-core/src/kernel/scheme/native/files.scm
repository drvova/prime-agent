;; The Scheme side of the file tools, after the native tools' `%native`.
(define/kw (fs-symbol name max-references: [max-references (void)])
  (%native "fs-symbol"
           (%hash-insert (%tool-options 'max-references max-references) 'name name)))
;; `edits` is the patch, data rather than options: it stays a hash or a list.
(define/kw (fs-edit path edits
                 view: [view (void)] on-stale: [on-stale (void)] force: [force (void)])
  (%native "fs-edit"
           (%hash-insert (%hash-insert (%tool-options 'view view 'on-stale on-stale 'force force)
                                     'path path)
                        'edits edits)))
(define/kw (fs-write path text force: [force (void)])
  (%native "fs-write"
           (%hash-insert (%hash-insert (%tool-options 'force force)
                                     'path path)
                        'text text)))
