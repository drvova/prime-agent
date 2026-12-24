;; `(%deprecated name)`: print the notice for `name` the first time.
(define (%deprecated name)
  (let ([notice (%deprecation-notice name)])
    (when (> (string-length notice) 0) (displayln notice))))
