# The images a prompt's `@` mentions attach (pa-tui's mention pills, the TS
# editor's `@file` expansion): a word `@path` naming a PNG, JPEG, GIF or
# WebP file under the session's folder rides the prompt as an image
# ({:data :mime}, base64), the mention staying in the text so the model
# knows the file. A mention of anything else, a missing file, or an image
# past `max-image-bytes` attaches nothing. The files are read off the paint
# path (src/tui.janet reads them on a thread of its own as the prompt is
# sent).

(import ../attach :as attach)

(def max-image-bytes
  "The largest image file a mention attaches (pa-tui's paste limit)."
  (* 20 1024 1024))

(def- mention-peg
  (peg/compile ~{:main (any (+ (* (+ (> -1 :s) (> 0 (! (> -1 1)))) "@" (<- (some (if-not :s 1)))) 1))}))

(defn paths
  "The paths the `@` words of `text` mention, each once, in order."
  [text]
  (distinct (filter |(not (or (empty? $) (string/has-suffix? "/" $))) (peg/match mention-peg text))))

(defn read-images
  ```The images `text`'s mentions name, read from `cwd` (a relative path
  resolves against it), each file once: [{:data :mime} ...].```
  [text cwd]
  (def out @[])
  (each full (distinct (map |(if (string/has-prefix? "/" $) $ (string cwd "/" $)) (paths text)))
    (def st (os/stat full))
    (when (and st (= (st :mode) :file) (<= (st :size) max-image-bytes))
      (def bytes (slurp full))
      (when-let [info (attach/image-info bytes)]
        (array/push out {:data (attach/base64 bytes) :mime (info :mime)}))))
  out)
