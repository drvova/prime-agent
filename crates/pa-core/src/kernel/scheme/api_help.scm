;; `(api-help [topic] search: limit:)`: the kernel API reference, read from a cell.
(define/kw (api-help [topic #f] search: [query #f] limit: [limit 5])
  (cond
    [(and topic query) (error 'api-help "pass a topic or search:, not both")]
    [query
     (unless (string? query)
       (error 'api-help "search: must be a string"))
     (let ([limit (%integer "api-help" "limit:" limit)])
       (unless (> limit 0)
         (error 'api-help "limit: must be at least 1"))
       (display (%api-search-text query limit)))]
    [else
     (display (%api-help-text (or topic "")))]))
