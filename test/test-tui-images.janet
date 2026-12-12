# Inline images without a pixel protocol, pure (pa-tui `inline_image/`):
# inflate and the PNG decoder, the half-block cells and the sixel encoder
# with its palette, the terminal's cell size, and the chat painting a
# decoded image's cells.
(use ./harness)
(import ./wire_frames :as frames)
(import ../src/std/inflate :as inflate)
(import ../src/std/png :as png)
(import ../src/tui/raster :as raster)
(import ../src/tui/images :as images)
(import ../src/tui/keys :as keys)
(import ../src/tui/app :as app)
(import ../src/tui/layout :as layout)
(import ../src/tui/screen :as screen)
(import ../src/tui/mention_images :as mention-images)
(import ../src/tui/editor :as editor)

(def squares (string ;(seq [i :range [0 40]] (string i " squared is " (* i i) "; "))))
(def- text-z "eAEBUQCu/2FiY2FiY2FiYyBoZWxsbyBoZWxsbyBoZWxsb2FiY2FiY2FiYyBoZWxsbyBoZWxsbyBoZWxsb2FiY2FiY2FiYyBoZWxsbyBoZWxsbyBoZWxsb9G6His=")

(deftest inflate-decodes-stored-fixed-and-dynamic-blocks-within-its-bound
  (def hello (string/repeat "abcabcabc hello hello hello" 3))
  # Stored, fixed Huffman, dynamic Huffman (python's zlib at levels 0 and 9).
  (is= [hello hello squares]
       (freeze (map |(string (inflate/zlib (images/base64-decode $) 10000))
            [text-z "eAFLTEpOBCOFjNScnHxkMpEsKQDRuh4r"
             (string "eNpdkjEOQzEIQ6/CEQIkJFFOU6kdOrZV71/8J9wxCNnPJk0+r+/t/bjL8yPtiNa3HrH67ke8vveRTvtxZNSBjSNRB54bkyRTY9VB"
                     "pMmug5UU2simAZRJDVsEqz2V1Jkv3ZSRdxIpQ4Nag3Ngi8BtQYvQ3eC4OS86JPoOeiP63rHFVa/UMqIflo5G9GMmlxF9gN6IPq4t"
                     "op+XFtHPy5GrB5cT/Qa9E/1GRufuG6pwLr+hMef2FcX64FMigQfPcCanCOq4pq+/m8OXQujA3/gBwDjbFQ==")])))
  (throws (inflate/zlib (images/base64-decode text-z) 20) "image data too large"))

(deftest a-png-decodes-to-straight-rgba-with-its-transparency-and-interlacing
  # 3 x 2 RGBA.
  (is= {:width 3 :height 2
        :pixels (string/from-bytes 255 0 0 255 0 255 0 128 0 0 255 0 10 20 30 255 40 50 60 255 70 80 90 200)}
       (let [p (png/decode (images/base64-decode
                             (string "iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAYAAACddGYaAAAAIUlEQVR4nAXBsQEAIAyAMFydnbm17/UqTAgiBuLcZyrqfmqZ"
                                     "BzYbJdKrAAAAAElFTkSuQmCC")))]
         (freeze p)))
  # 5 x 5 Adam7-interlaced palette whose third entry is transparent.
  (def red [255 0 0 255])
  (def blue [0 0 255 255])
  (def clear [0 255 0 0])
  (is= (string/from-bytes ;(mapcat |([red blue clear] (% $ 3)) (seq [y :range [0 5] x :range [0 5]] (+ x y))))
       (string ((png/decode (images/base64-decode
                              (string "iVBORw0KGgoAAAANSUhEUgAAAAUAAAAFCAMAAAHNtuZBAAAAIGNIUk0AAHomAACAhAAA+gAAAIDoAAB1MAAA6mAAADqYAAAX"
                                      "cJy6UTwAAAAJUExURQD/AP8AAAAA/2zuq2cAAAABdFJOUwBA5thmAAAAB3RJTUUH6gwLETAyY49WcAAAAB5JREFUCNdjYGRgAkIg"
                                      "YGRgYGIEISADLMYIFGYEUQABywAbmywDAgAAAABJRU5ErkJggg==")))
                :pixels)))
  (throws (png/decode "GIF89a") "not a PNG image")
  (throws (png/decode (string "\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR\0\0\x4e\x20\0\0\0\x01\x08\x06\0\0\0\0\0\0\0"))
          "image too large to decode (20000×1)"))

(defn- rgba [w h pixels] {:width w :height h :pixels (string/from-bytes ;(flatten pixels))})

(deftest the-half-blocks-paint-two-pixels-a-cell
  # Top opaque over bottom opaque, top only, bottom only, neither.
  (is= @[@[["▀" "38;2;1;2;3;48;2;4;5;6"] ["▀" "38;2;7;8;9"] ["▄" "38;2;10;11;12"] [" " nil]]]
       (raster/half-block-lines (rgba 4 2 [[1 2 3 255] [7 8 9 255] [0 0 0 0] [0 0 0 0]
                                           [4 5 6 255] [0 0 0 0] [10 11 12 255] [0 0 0 0]])
                                4 1))
  # Cells of one style share a span; the 256-colour cube paints through its mapping.
  (is= @[@[["▀▀" "38;5;9;48;5;9"]]]
       (raster/half-block-lines (rgba 2 2 (array/new-filled 4 [255 0 0 255])) 2 1 :256 (fn [r g b] 9)))
  # A box-filtered downscale averages by alpha: a transparent neighbour never darkens.
  (is= (rgba 1 1 [[200 100 50 127]]) (freeze (raster/resample (rgba 2 1 [[200 100 50 255] [0 0 0 0]]) 1 1))))

(deftest sixel-encodes-colour-registers-bands-and-runs
  # 5 x 7: red everywhere but one transparent pixel at (0, 6), two bands.
  (def px (array/new-filled 35 [255 0 0 255]))
  (put px 30 [0 0 0 0])
  (is= "\eP0;1;0q\"1;1;5;7#0;2;100;0;0#0!5~-#0?!4@-\e\\" (raster/sixel (rgba 5 7 px))))

(deftest a-few-colours-are-kept-exactly
  (def teal [17 130 141 255])
  (def coral [250 120 99 255])
  (is= {:palette [[17 130 141] [250 120 99]] :indices [0 1 nil 0]}
       (freeze (raster/quantize (rgba 2 2 [teal coral [0 0 0 0] teal])))))

(deftest a-rich-gradient-reduces-to-the-register-limit-and-keeps-its-mean
  (def w 512)
  (def h 64)
  (def img (rgba w h (seq [y :range [0 h] x :range [0 w]] [(div x 2) (* y 4) (bxor (div x 2) 0x5a) 255])))
  (def q (raster/quantize img))
  (is (<= (length (q :palette)) raster/max-colors))
  (def source-red (div (sum (seq [i :range [0 (* w h)]] ((img :pixels) (* 4 i)))) (* w h)))
  (def mapped-red (div (sum (map |(((q :palette) $) 0) (q :indices))) (* w h)))
  (is (<= (math/abs (- source-red mapped-red)) 2) [source-red mapped-red]))

(deftest the-cell-size-comes-from-the-terminal-or-sixel-falls-back-to-the-half-blocks
  (is= [[0 0] [9 18] nil [10 20] [10 20] [10 20] [9 18]]
       [(images/cell-size :half-block {} nil) (images/cell-size :sixel {} [9 18]) (images/cell-size :sixel {} nil)
        (images/cell-size :sixel {"WT_SESSION" "1"} [9 18]) (images/cell-size :sixel {images/override-var "sixel"} nil)
        (images/cell-size :kitty {} nil) (images/cell-size :iterm2 {} [9 18])])
  (is= @["a" {:cell-pixels [9 18]} "b"] (keys/decode (keys/decoder) "a\e[6;18;9tb"))
  # A sixel terminal without a size draws the half-blocks until its answer comes.
  (def a (app/make {:cwd "/" :model "faux" :env {"TERM" "foot"}}))
  (is= [:half-block true] [(a :image-protocol) (a :cell-size-wanted)])
  (app/key a {:cell-pixels [9 18]})
  (is= [:sixel [9 18] nil] [(a :image-protocol) (a :cell-pixels) (a :cell-size-wanted)])
  (is= :sixel ((app/make {:cwd "/" :model "faux" :env {"TERM" "foot"} :cell-pixels [8 16]}) :image-protocol)))

(def- dot (string "iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAYAAACddGYaAAAAIUlEQVR4nAXBsQEAIAyAMFydnbm17/UqTAgiBuLcZyrqfmqZ"
                  "BzYbJdKrAAAAAElFTkSuQmCC"))

(deftest a-decoded-image-paints-its-half-blocks-and-a-broken-one-its-name
  (def a (app/make {:cwd "/" :model "faux" :env {"TMUX" "x"}}))
  (app/attach a "s1" {:model "faux" :messages []})
  (app/event a (frames/call "c1" "(attach-image \"x.png\")"))
  (app/event a (frames/result "c1" {:status "ok" :value "nil" :images [{:mimeType "image/png" :data dot}]}))
  (layout/frame a 60 30)
  # The frame wants the decode; the run loop's answer paints its cells.
  (def [[img cols rows]] (a :image-wanted))
  (is= [1 1] [cols rows])
  (put (a :image-renders) [img cols rows] (images/render (img :data) cols rows :half-block [0 0] :truecolor nil))
  (def scr (layout/frame a 60 30))
  (is (find |(string/find "▄" (screen/row-text scr $)) (range 30)) (screen/text scr))
  (is= @[] (a :image-wanted))
  (put (a :image-renders) [img cols rows] {:error "invalid deflate code"})
  (is (string/find "[image image/png 3×2]" (screen/text (layout/frame a 60 30)))))

(deftest an-at-mention-of-an-image-file-attaches-it-and-counts-the-pill
  (def dir (string (os/getenv "TMPDIR" "/tmp") "/pa-mention-" (os/time) "-" (math/floor (* 1e6 (os/clock)))))
  (os/mkdir dir)
  (defer (os/execute ["rm" "-rf" dir] :p)
    (def gif "GIF89a\x01\x00\x01\x00\x00\x00\x00;")
    (spit (string dir "/dot.gif") gif)
    (spit (string dir "/notes.txt") "not an image")
    (os/mkdir (string dir "/sub"))
    # Images only, each once, a relative path from the folder or an absolute one;
    # an address, a folder, a text file and a missing file attach nothing.
    (is= @[{:data "R0lGODlhAQABAAAAADs=" :mime "image/gif"}]
         (mention-images/read-images (string "see @dot.gif and @notes.txt, mail a@dot.gif, @sub/ @gone.png @" dir "/dot.gif")
                                     dir))
    (def a (app/make {:cwd dir :model "faux" :env {}}))
    (app/attach a "s1" {:model "faux"})
    (app/take-effects a)
    (editor/set-text (a :editor) "look at @dot.gif")
    (app/key a "enter")
    (is= [[:prompt "look at @dot.gif"] 1] [(last (app/take-effects a)) (get-in a [:counters :tui_mention_pill_count])])))

(report)

(deftest a-png-encodes-filtered-and-deflated-and-decodes-back
  # A 64 x 48 gradient with a repeating stripe: each row's filter and the
  # LZ77 matches take it far below its 12 KiB of pixels, and it decodes to
  # the same pixels.
  (def pixels (buffer/new (* 64 48 4)))
  (for y 0 48 (for x 0 64 (buffer/push-byte pixels (* 4 x) (* 5 y) (if (< (% x 8) 4) 200 0) 255)))
  (def encoded (png/encode 64 48 pixels))
  (is= [true {:width 64 :height 48 :pixels (string pixels)}]
       [(< (length encoded) 1000) (let [p (png/decode encoded)] {:width (p :width) :height (p :height) :pixels (string (p :pixels))})]))
