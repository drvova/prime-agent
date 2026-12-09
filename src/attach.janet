# `attach-image`: put image files, or pages of a PDF, into the model's
# context. Reading an image's bytes does not show it; this does: the images
# ride the result of the cell that attached them, and the model's next
# request carries them (a model without image input sees a placeholder).
#
# Ported from pa-core's `kernel/scheme/attach.rs` and `attach/pdf.rs`. PNG,
# JPEG, GIF and WebP are recognized by their bytes, and their size read from
# their headers. PDF pages are rendered by poppler (`pdftoppm`, `pdfinfo`)
# found on the session's PATH. Not ported: scaling (an image is sent as it
# is, and one over `max-image-bytes` is refused), `crop:` and `ask:`.

(use ./dsl)
(import ./types :as types)
(import ./shell :as shell)
(import ./ai/oauth :as oauth)

(def max-image-bytes "The largest image file sent (its base64 stays under 5 MB)." (* 3750 1024))
(def max-pdf-pages "Pages one call renders at most." 10)
(def pdf-dpi "The resolution PDF pages are rendered at." 100)

(defn- be16 [b at] (+ (* 256 (b at)) (b (inc at))))
(defn- le16 [b at] (+ (b at) (* 256 (b (inc at)))))
(defn- be32 [b at] (+ (* 16777216 (b at)) (* 65536 (b (+ at 1))) (* 256 (b (+ at 2))) (b (+ at 3))))
(defn- le24 [b at] (+ (b at) (* 256 (b (+ at 1))) (* 65536 (b (+ at 2)))))

(defn- jpeg-size [b]
  (var i 2)
  (var size nil)
  (while (and (not size) (< (+ i 9) (length b)) (= (b i) 0xff))
    (def m (b (inc i)))
    (if (and (<= 0xc0 m 0xcf) (not (index-of m [0xc4 0xc8 0xcc])))
      (set size [(be16 b (+ i 7)) (be16 b (+ i 5))])
      (+= i (+ 2 (be16 b (+ i 2))))))
  size)

(defn- webp-size [b]
  (case (string/slice b 12 16)
    "VP8 " [(band (le16 b 26) 0x3fff) (band (le16 b 28) 0x3fff)]
    "VP8L" [(+ 1 (bor (blshift (band (b 22) 0x3f) 8) (b 21)))
            (+ 1 (bor (blshift (band (b 24) 0xf) 10) (blshift (b 23) 2) (brshift (band (b 22) 0xc0) 6)))]
    "VP8X" [(+ 1 (le24 b 24)) (+ 1 (le24 b 27))]
    nil))

(defn image-info
  ```The format and pixel size of an image's bytes: {:mime :format :width
  :height}, or nil for bytes that are not PNG, JPEG, GIF or WebP.```
  [b]
  (def n (length b))
  (def [mime fmt size]
    (cond
      (and (>= n 24) (= (string/slice b 0 8) "\x89PNG\r\n\x1a\n")) ["image/png" "PNG" [(be32 b 16) (be32 b 20)]]
      (and (>= n 10) (index-of (string/slice b 0 6) ["GIF87a" "GIF89a"])) ["image/gif" "GIF" [(le16 b 6) (le16 b 8)]]
      (and (>= n 4) (= (b 0) 0xff) (= (b 1) 0xd8)) ["image/jpeg" "JPEG" (jpeg-size b)]
      (and (>= n 30) (= (string/slice b 0 4) "RIFF") (= (string/slice b 8 12) "WEBP")) ["image/webp" "WebP" (webp-size b)]
      [nil nil nil]))
  (when (and mime size) {:mime mime :format fmt :width (size 0) :height (size 1)}))

(defn base64
  "Standard base64 with padding."
  [data]
  (def s (string/replace-all "_" "/" (string/replace-all "-" "+" (oauth/base64url data))))
  (string s (string/repeat "=" (% (- 4 (% (length s) 4)) 4))))

(defn parse-pages
  ```The page numbers `pages` names: an integer, a list of them, or a string
  of numbers and ranges ("2-5", "1,3,7-9"); nil means the first page.```
  [pages]
  (def out
    (cond
      (nil? pages) @[1]
      (int? pages) @[pages]
      (indexed? pages) (array ;pages)
      (string? pages)
      (mapcat (fn [part]
                (def ends (map |(scan-number (string/trim $)) (string/split "-" part)))
                (unless (and (all int? ends) (<= 1 (length ends) 2))
                  (errorf "attach-image: cannot read pages %j" pages))
                (range (first ends) (inc (last ends))))
              (string/split "," pages))
      (errorf "attach-image: pages is a number, a list of numbers or a string like \"1,3-5\", got %j" pages)))
  (unless (all |(and (int? $) (pos? $)) out) (errorf "attach-image: pages are numbers from 1, got %j" pages))
  (when (> (length out) max-pdf-pages)
    (errorf "attach-image: at most %d pages in a call, got %d" max-pdf-pages (length out)))
  out)

(defn- run-tool [scope argv]
  (def r (shell/run scope (string/join (map shell/sh-quote argv) " ") :timeout 60))
  (when (= (r :exit) 127)
    (errorf "attach-image: rendering a PDF needs poppler (%s) on PATH; install poppler-utils" (first argv)))
  (unless (zero? (r :exit)) (errorf "attach-image: %s failed: %s" (first argv) (string/trim (r :stderr))))
  (r :stdout))

(defn- pdf-pages [scope full shown pages]
  (def info (run-tool scope ["pdfinfo" full]))
  (def total (or (some |(when (string/has-prefix? "Pages:" $) (scan-number (string/trim (string/slice $ 6))))
                       (string/split "\n" info))
                 (errorf "attach-image: pdfinfo named no page count for %s" shown)))
  (def wanted (parse-pages pages))
  (when-let [bad (find |(> $ total) wanted)]
    (errorf "attach-image: %s has %d page%s, no page %d" shown total (if (= total 1) "" "s") bad))
  (def tmp (string (string/trimr (get-in scope [:env "TMPDIR"] "/tmp") "/") "/pa-attach-"
                   (string/join (map |(string/format "%02x" $) (os/cryptorand 6)))))
  (seq [p :in wanted]
    (run-tool scope ["pdftoppm" "-png" "-r" (string pdf-dpi) "-f" (string p) "-l" (string p) "-singlefile" full tmp])
    (def png (string tmp ".png"))
    (def bytes (defer (os/rm png) (slurp png)))
    [bytes (string shown " page " p " of " total) (string " at " pdf-dpi " dpi")]))

(def-tool attach-image
  ```Load image files (PNG, JPEG, GIF, WebP), or pages of a PDF, into your
  context so you can see them: the only way to see an image, since reading
  its bytes does not show it. `path` is one path or a list of them. Returns a
  line saying what was loaded. A PDF loads its first page, or those :pages
  names (a number, a list, or a string such as "2-5" or "1,3,7-9"; at most
  10), rendered by poppler (pdftoppm and pdfinfo on PATH). An image over
  3.75 MB is refused; it is not scaled.```
  {:effect :read}
  [path [:or :string [:array :string]] &named pages [:maybe :any]]
  (def scope (ctx :scope))
  (def paths (if (string? path) [path] path))
  (when (empty? paths) (error "attach-image: give at least one path"))
  (def loaded
    (mapcat
      (fn [p]
        (def full (types/scope-path scope p))
        (def bytes (or (try (slurp full) ([_] nil)) (errorf "attach-image: cannot read %s" p)))
        (if (= (string/slice bytes 0 (min 5 (length bytes))) "%PDF-")
          (pdf-pages scope full p pages)
          (do (when pages (errorf "attach-image: :pages is for a PDF, and %s is not one" p))
            [[bytes p ""]])))
      paths))
  (def lines
    (seq [[bytes label note] :in loaded]
      (def info (or (image-info bytes)
                    (errorf "attach-image: %s is not a PNG, JPEG, GIF, WebP or PDF file" label)))
      (when (> (length bytes) max-image-bytes)
        (errorf "attach-image: %s is %d bytes, over the %d an image may have" label (length bytes) max-image-bytes))
      (def K (ctx :kernel))
      (unless (K :images) (put K :images @[]))
      (array/push (K :images) {:data (base64 bytes) :mime (info :mime)})
      (string label " (" (info :format) " " (info :width) "x" (info :height) note ")")))
  (string "Attached " (string/join lines ", ")))
