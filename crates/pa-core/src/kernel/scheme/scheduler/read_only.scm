;; The kernel's read-only host functions, as the kernel binds them: a `map` or `for-each` of one
;; of them over two or more items runs as a fan-out (chez/prelude/lists.ss `%overlapped?`). Each
;; only reads (a search, a page, a crawl, a kept output) or asks the session's model a stateless
;; question, so running the items' calls together changes nothing a plain loop shows but how
;; long it takes. Loaded after their sources.
(set! %read-only-functions
  (map (lambda (name) (top-level-value name)) '(web-search web-read web-crawl output-read rlm-query)))
