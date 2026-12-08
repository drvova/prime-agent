;; Load image files (PNG, JPEG, GIF, WebP) into the model's context so it can
;; see them; a line saying what was loaded and, for each image that was
;; changed to fit (scaled, re-encoded as PNG or JPEG, padded), how its
;; coordinates map back to the file. crop: (list x y w h) loads that region
;; of one image, in its pixels, at full detail. A PDF loads its pages rendered
;; as images: the first, or those pages: names (a number, a list of them, or
;; a string such as "2-5"), at most 10 in a call. ask: question shows the
;; images and the question to a model that sees images in a request of their
;; own and returns its answer instead of loading them. On a session whose
;; model takes no images, the imageModel setting's model describes them as
;; text instead. The files are not changed. Raises when no model that sees
;; images is available, a path is not a readable image or PDF, a page is past
;; the PDF's last, or the region is not inside its image.
;; A keyword: the symbol `name:` the front end reads `name:` as.
(define (%attach-option? value)
  (and (symbol? value) (%starts-with? (symbol->string value) "#:")))
;; crop:, pages: and ask: are bound and also left in the rest list,
;; where this loop drops them from the paths and refuses any other option, or
;; one given twice (a contract does not check a function with a rest
;; parameter).
(define/kw (attach-image crop: [crop #f] pages: [pages #f] ask: [ask #f] . arguments)
  (let loop ([rest arguments] [paths '()] [given '()])
    (cond
      [(null? rest) (%attach-images (reverse paths) crop pages ask)]
      [(%attach-option? (car rest))
       (let* ([option (car rest)] [name (%print option 'write)])
         (unless (memq option (list crop: pages: ask:))
           (error 'attach-image (string-append "unknown option " name
                                 "; its options are crop: (list x y w h), pages: (a page number, a list of them, or a string such as \"2-5\") and ask: question")))
         (when (memq option given)
           (error 'attach-image (string-append "option " name " is given twice: pass it once")))
         (when (null? (cdr rest))
           (error 'attach-image (string-append "option " name " has no value: write " name
                                 (cond
                                   [(eq? option crop:) " followed by (list x y w h)"]
                                   [(eq? option pages:) " followed by a page number, a list of them, or a string such as \"2-5\""]
                                   [else " followed by a question string"]))))
         (loop (cddr rest) paths (cons option given)))]
      [else (loop (cdr rest) (cons (car rest) paths) given)])))
(define (%attach-images paths crop pages ask)
  (when (null? paths)
    (error 'attach-image "pass at least one image path"))
  (let* ([model (%host-request "model.info" (%hash 'type "model.info"))]
         [input (%field model 'input #f)])
    (%cell "attach-images" paths crop pages ask (and (list? input) (member "image" input) #t))))
