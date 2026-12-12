# Pasting an image into the prompt (pa-tui `clipboard_image.rs`,
# `image_markers.rs`, `pasted_image_path.rs`): the bytes a paste read, the
# `[image #N]` marker it leaves, the prompt that carries the images its
# markers still name, and the image file a pasted path names.
(use ./harness)
(import ../src/tui/app :as app)
(import ../src/tui/editor :as editor)
(import ../src/tui/image_paste :as image-paste)
(import ../src/attach :as attach)

(def tmp (string (os/getenv "TMPDIR" "/tmp") "/pa-tui-image-paste-" (os/time) (math/floor (* 1e6 (os/clock)))))
(os/mkdir tmp)

# A 1x1 PNG's signature and header (enough for its format and size).
(def png (string "\x89PNG\r\n\x1a\n" "\0\0\0\rIHDR" "\0\0\0\x01\0\0\0\x01" "\x08\x02\0\0\0"))

(defn- attached []
  (def a (app/make {:cwd tmp :model "faux" :env {"HOME" tmp}}))
  (app/attach a "s1" {:model "faux" :messages []})
  (app/take-effects a)
  a)
(defn- last-notice [a] (get (last (get-in a [:chat :entries])) :text))

(deftest a-pasted-image-rides-the-prompt-while-its-marker-stays
  (def a (attached))
  (app/key a "ctrl+v")
  (is= @[[:paste-image]] (app/take-effects a))
  (image-paste/pasted a (image-paste/from-bytes png "clipboard"))
  (image-paste/pasted a (image-paste/from-bytes png "clipboard"))
  (is= ["[image #1][image #2]" "Attached image #2 (PNG, 1 KB)"] [(editor/text (a :editor)) (last-notice a)])
  # Deleting the first marker drops its image: only #2 rides the prompt.
  (editor/set-text (a :editor) "see [image #2]")
  (app/take-effects a)
  (app/key a "enter")
  (def image {:data (attach/base64 png) :mime "image/png"})
  (is= [:prompt "see [image #2]" nil @[image]] (last (app/take-effects a)))
  (is= 2 (get-in a [:counters :tui_image_paste_count])))

(deftest past-the-retained-budget-the-oldest-unmarked-image-is-dropped
  (def a (attached))
  # One 30 MiB string shared by every paste: three pastes hold 90 MiB of image data.
  (def big {:source "clipboard" :outcome "attached" :format "png" :bytes 1
            :image {:data (string/repeat "x" (* 30 1024 1024)) :mime "image/png"}})
  (image-paste/pasted a big)
  (image-paste/pasted a big)
  # #1's marker leaves the editor; #2's stays.
  (editor/set-text (a :editor) "[image #2]")
  (image-paste/pasted a big)
  (is= @[2 3] (sort (keys (a :pasted-images)))))

(deftest a-clipboard-without-an-image-or-one-too-large-says-so
  (def a (attached))
  (image-paste/pasted a {:source "clipboard" :outcome "no_image"})
  # A refused paste is reported but not counted.
  (is= ["Clipboard has no image (PNG, JPEG, GIF, or WebP)." "" nil]
       [(last-notice a) (editor/text (a :editor)) (get-in a [:counters :tui_image_paste_count])])
  (def big (image-paste/from-bytes (string png (buffer/new-filled image-paste/max-image-bytes)) "clipboard"))
  (image-paste/pasted a big)
  (is= "Image too large: 20.0 MB (limit 20.0 MB)." (last-notice a))
  (is= [:track "tui image paste" {:source "clipboard" :outcome "too_large" :format "none"}]
       (last (filter |(= :track (first $)) (app/take-effects a)))))

(deftest a-pasted-path-to-an-image-file-attaches-it-and-other-text-pastes
  (def file (string tmp "/shot one.png"))
  (defer (each f [file (string tmp "/notes.txt")] (os/rm f))
    (spit file png)
    (spit (string tmp "/notes.txt") "x")
    (is= [file file file nil nil nil]
         [(image-paste/path-of (string "'" file "'") tmp)
          (image-paste/path-of (string tmp "/shot\\ one.png") tmp)
          (image-paste/path-of (string "file://" tmp "/shot%20one.png") tmp)
          (image-paste/path-of (string tmp "/notes.txt") tmp)
          (image-paste/path-of (string tmp "/missing.png") tmp)
          (image-paste/path-of (string file "\n" file) tmp)])
    (def a (attached))
    (app/key a {:paste "~/shot\\ one.png"})
    (app/key a {:paste "plain text"})
    (is= [@[[:paste-image file]] "plain text"] [(app/take-effects a) (editor/text (a :editor))])))

(os/rmdir tmp)
