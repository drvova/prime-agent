# Pasting an image into the prompt (pa-tui `clipboard_image.rs`,
# `image_markers.rs`, `pasted_image_path.rs`, `app.clipboard.pasteImage`
# Ctrl+V): the clipboard's image (a PNG, JPEG, GIF or WebP, read through
# `wl-paste` on Wayland or `xclip` on X11, off the paint path by the run
# loop's [:paste-image] effect), or an image file whose path is pasted
# (dragged in), goes into the editor as an `[image #N]` marker while its
# bytes wait here. The markers left in a submitted prompt decide which
# images ride it: deleting a marker drops its image. An image past 20 MB, a
# clipboard without one or a file that does not read says so. `tui image
# paste` reports each paste (source, outcome, format).

(import ./keybindings :as kb)
(import ./editor :as editor)
(import ./screens :as screens)
(import ../attach :as attach)
(import ../kernel/processes :as processes)
(import ../std/deadline :as deadline)

(kb/define "app.clipboard.pasteImage" ["ctrl+v"] "Paste image from clipboard")

(def max-image-bytes "The largest image a paste attaches (pa-tui's MAX_PASTED_IMAGE_BYTES)." (* 20 1024 1024))
(def retained-bytes
  "The most pasted image data held for markers (pa-tui's session MAX_PASTED_IMAGE_BYTES): past it the oldest images no marker in the editor or its history names are dropped."
  (* 64 1024 1024))
(def- read-limit "The most bytes a clipboard program's output is read to." (* 50 1024 1024))
(def- mime-types ["image/png" "image/jpeg" "image/gif" "image/webp"])

(defn size-text
  "`bytes` as pa-types' image_size_text: whole kilobytes (rounded up) under a megabyte, else megabytes to a tenth."
  [bytes]
  (if (< bytes (* 1024 1024))
    (string (math/ceil (/ bytes 1024)) " KB")
    (let [tenths (div (* bytes 10) (* 1024 1024))] (string (div tenths 10) "." (% tenths 10) " MB"))))

(defn- messages [outcome bytes]
  (case outcome
    "no_image" "Clipboard has no image (PNG, JPEG, GIF, or WebP)."
    "too_large" (string "Image too large: " (size-text bytes) " (limit " (size-text max-image-bytes) ").")
    "unreadable" "Clipboard image could not be read in a supported format."))

(defn from-bytes
  ```A paste of image bytes `b` from `source`: {:outcome "attached" :image
  {:data :mime} :format :bytes}, or {:outcome "too_large"|"no_image"}.```
  [b source]
  (def info (attach/image-info b))
  (cond
    (> (length b) max-image-bytes) {:source source :outcome "too_large" :bytes (length b)}
    (nil? info) {:source source :outcome "no_image"}
    {:source source :outcome "attached" :bytes (length b)
     :format (case (info :mime) "image/png" "png" "image/jpeg" "jpeg" "image/gif" "gif" "image/webp" "webp")
     :image {:data (attach/base64 b) :mime (info :mime)}}))

(defn path-of
  ```The image file a pasted `text` names: one line, maybe quoted, an
  absolute path, `~/...` (`home`) or a file:// URL, with shell escapes
  undone, ending in .png, .jpg, .jpeg, .gif or .webp and naming a file;
  nil for anything else (the paste is then text).```
  [text home]
  (def t (string/trim text))
  (def bare (if-let [q (find |(and (> (length t) 1) (string/has-prefix? $ t) (string/has-suffix? $ t)) ["\"" "'"])]
              (string/slice t 1 -2) t))
  (unless (or (empty? bare) (string/find "\n" bare) (string/find "\0" bare))
    (def unescaped (peg/replace-all ~(* "\\" (<- 1)) (fn [_ c] c) bare))
    (def p
      (cond
      (string/has-prefix? "file://" bare) (string (peg/replace-all ~(* "%" (<- (2 (range "09" "af" "AF")))) (fn [_ h] (string/from-bytes (scan-number h 16)))
                                                                   (string/slice bare 7)))
      (string/has-prefix? "~/" bare) (when home (string home "/" (string/slice unescaped 2)))
      (string/has-prefix? "/" bare) (string unescaped)))
    (when (and p (peg/match ~(* (thru (* "." (+ "png" "jpg" "jpeg" "gif" "webp") -1))) (string/ascii-lower p))
               (= :file (os/stat p :mode)))
      p)))

(defn- run-for-output
  # Program `argv`'s standard output when it exits 0 within `timeout`
  # seconds (at most `read-limit` bytes); nil otherwise. One past its
  # deadline is killed and reaped.
  [argv timeout env]
  (def null (file/open "/dev/null" :w))
  (def [started p] (protect (os/spawn argv :pe (merge env {:in null :out :pipe :err null}))))
  (defer (file/close null)
    (when started
      (def exited (ev/chan 1))
      (def out @"")
      (ev/go (fn []
               (while (and (< (length out) read-limit) (ev/read (p :out) 65536 out)))
               (ev/give exited (os/proc-wait p)))
             nil (ev/chan 1))
      (def [ok r] (protect (deadline/within timeout (fn [] (ev/take exited)))))
      (def code (if (and ok (not= r :timed-out)) r (do (processes/signal-child p :kill) (ev/take exited) nil)))
      (os/proc-close p)
      (when (and (= 0 code) (<= (length out) read-limit)) (string out)))))

(defn read-clipboard
  ```The clipboard's image bytes in environment `env`, through `wl-paste`
  on Wayland, else `xclip` on X11 (a program that does not start reads as
  none), preferring the types in PNG, JPEG, GIF, WebP order; nil when none.```
  [env]
  (defn lines [s] (filter |(not (empty? $)) (map string/trim (string/split "\n" (or s "")))))
  (defn listed [types] (find |(index-of $ (map |(string/ascii-lower (first (string/split ";" $))) types)) mime-types))
  (defn image? [b] (when (and b (attach/image-info b)) b))
  (or (when (get env "WAYLAND_DISPLAY")
        (when-let [t (listed (lines (run-for-output ["wl-paste" "--list-types"] 1 env)))]
          (image? (run-for-output ["wl-paste" "--type" t "--no-newline"] 3 env))))
      (when (get env "DISPLAY")
        (def offered (listed (lines (run-for-output ["xclip" "-selection" "clipboard" "-t" "TARGETS" "-o"] 1 env))))
        (some |(image? (run-for-output ["xclip" "-selection" "clipboard" "-t" $ "-o"] 3 env))
              (distinct [;(if offered [offered] []) ;mime-types])))))

(defn pasted
  ```A paste's result (`from-bytes`'s, or {:source :outcome "unreadable"}):
  an attached image goes into the editor as its marker; otherwise the chat
  says why. Either way `tui image paste` reports it; an attached one also
  counts in tui_image_paste_count.```
  [app r]
  (screens/effect app :track "tui image paste" {:source (r :source) :outcome (r :outcome) :format (get r :format "none")})
  (if (= (r :outcome) "attached")
    (let [n (inc (get app :image-paste-count 0))]
      # Only an attached image counts (pa-cli's image_paste).
      (screens/count-use app :tui_image_paste_count)
      (put app :image-paste-count n)
      (put-in app [:pasted-images n] (r :image))
      # Over the budget the oldest images whose markers the editor's text
      # and history no longer hold are dropped (pa-tui `remember_pasted_image`).
      (def held (app :pasted-images))
      (def live (string (editor/text (app :editor)) "[image #" n "]" ;(get-in app [:editor :history] [])))
      (var total (sum (map |(length ($ :data)) held)))
      (each id (sort (keys held))
        (when (and (> total retained-bytes) (not (string/find (string "[image #" id "]") live)))
          (-= total (length ((held id) :data)))
          (put held id nil)))
      (editor/insert (app :editor) (string "[image #" n "]"))
      (screens/notice app (string "Attached image #" n " (" (string/ascii-upper (r :format)) ", " (size-text (r :bytes)) ")") :dim))
    (screens/notice app (messages (r :outcome) (r :bytes)) :warning)))

(defn marked
  "The pasted images whose `[image #N]` markers `text` holds, in paste order, each once."
  [app text]
  (def ids (distinct (peg/match ~(any (+ (* "[image #" (number (some (range "09"))) "]") 1)) text)))
  (seq [[n image] :in (sort (pairs (get app :pasted-images {}))) :when (index-of n ids)] image))

(put screens/actions "app.clipboard.pasteImage" (fn [app] (screens/effect app :paste-image) true))
