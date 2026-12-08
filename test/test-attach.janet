(use ./harness)
(import ../src/attach :as attach)
(import ../src/agent :as agent)
(import ../src/types :as types)
(import ../src/dsl :as dsl)
(import ../src/transcript :as transcript)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-attach-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

(def png (string "\x89PNG\r\n\x1a\n" "\0\0\0\x0dIHDR" "\0\0\x01\x2c" "\0\0\0\xc8" "\x08\x06\0\0\0"))
(def gif (string "GIF89a" "\x10\0" "\x20\0" "\0\0\0"))
(def jpeg (string "\xff\xd8" "\xff\xe0\0\x10JFIF\0\x01\x01\0\0\x01\0\x01\0\0" "\xff\xc0\0\x11\x08" "\x01\xe0" "\x02\x80" "\x03\x01\x22\0"))
(def webp (string "RIFF\0\0\0\0WEBP" "VP8X" "\x0a\0\0\0" "\0\0\0\0" "\x3f\0\0" "\x1f\0\0" "\0\0"))

(deftest formats-and-sizes-are-read-from-the-bytes
  (is= @[{:mime "image/png" :format "PNG" :width 300 :height 200}
        {:mime "image/gif" :format "GIF" :width 16 :height 32}
        {:mime "image/jpeg" :format "JPEG" :width 640 :height 480}
        {:mime "image/webp" :format "WebP" :width 64 :height 32}
        nil]
       (map attach/image-info [png gif jpeg webp "plain text"])))

(deftest base64-and-pages
  (is= @["" "QQ==" "QUI=" "QUJD" "+/8="] (map attach/base64 ["" "A" "AB" "ABC" "\xfb\xff"]))
  (is= @[@[1] @[3] @[1 3] @[1 3 4 5 7]] (map attach/parse-pages [nil 3 [1 3] "1,3-5,7"]))
  (throws (attach/parse-pages "1-11") "at most 10 pages")
  (throws (attach/parse-pages [0]) "pages are numbers from 1"))

(spit (string tmp "/shot.png") png)
(spit (string tmp "/notes.txt") "hello")

(deftest an-attached-image-rides-the-cell-result-into-the-conversation
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp)
            :script @[{:code "(attach-image \"shot.png\")"} {:text "I see it."}]}))
  (defer (agent/close-session s)
    (agent/run-turn s "look")
    (def m (find |(= ($ :role) :tool) (s :messages)))
    (is= ["\"Attached shot.png (PNG 300x200)\"" [{:data (attach/base64 png) :mime "image/png"}]]
         [(m :text) (m :images)])
    # The transcript keeps the image, and reads it back.
    (def row (transcript/message-row m {:id "e1" :ms 0}))
    (is= (m :images) ((transcript/row-message row) :images))))

(deftest a-cell-carries-only-the-images-it-attached
  (def s (agent/open-session
           {:scope (types/make-scope :cwd tmp)
            :script @[{:code "(attach-image \"shot.png\")"} {:code "1"} {:text "done"}]}))
  (defer (agent/close-session s)
    (agent/run-turn s "look")
    (is= @[1 nil] (map |(when-let [xs ($ :images)] (length xs)) (filter |(= ($ :role) :tool) (s :messages)))
         )))

(def kernel @{})
(def bin (string tmp "/bin"))
(os/mkdir bin)
# Stand-ins for poppler: pdfinfo names the page count, pdftoppm writes a PNG.
(spit (string bin "/pdfinfo") "#!/bin/sh\nprintf 'Title: x\\nPages:          3\\n'\n")
(spit (string bin "/pdftoppm") (string "#!/bin/sh\nfor last; do :; done\nprintf '" (string/join (map |(string/format "\\%03o" $) png)) "' > \"$last.png\"\necho \"$@\" >> " tmp "/calls\n"))
(os/chmod (string bin "/pdfinfo") 8r755)
(os/chmod (string bin "/pdftoppm") 8r755)
(spit (string tmp "/doc.pdf") "%PDF-1.4\n")
(def ctx {:scope (types/make-scope :cwd tmp :env {"PATH" (string bin ":/usr/bin:/bin") "TMPDIR" tmp}) :kernel kernel})
(defn T [& args] ((dsl/bind-tool attach/attach-image ctx) ;args))

(deftest pdf-pages-are-rendered-by-poppler
  (is= "Attached doc.pdf page 1 of 3 (PNG 300x200 at 100 dpi), doc.pdf page 3 of 3 (PNG 300x200 at 100 dpi)"
       (T "doc.pdf" :pages "1,3"))
  (is= 2 (length (kernel :images)))
  (is (string/has-prefix? "-png -r 100 -f 1 -l 1 -singlefile" (slurp (string tmp "/calls"))))
  (throws (T "doc.pdf" :pages 4) "doc.pdf has 3 pages, no page 4"))

(deftest what-is-not-an-image-is-refused
  (throws (T "notes.txt") "notes.txt is not a PNG, JPEG, GIF, WebP or PDF file")
  (throws (T "shot.png" :pages 1) ":pages is for a PDF")
  (throws (T "missing.png") "cannot read missing.png")
  (def no-poppler {:scope (types/make-scope :cwd tmp :env {"PATH" "/nonexistent"}) :kernel @{}})
  (throws ((dsl/bind-tool attach/attach-image no-poppler) "doc.pdf") "needs poppler (pdfinfo) on PATH"))

(os/execute ["rm" "-rf" tmp] :p)
(report)
