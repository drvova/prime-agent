# The clipboard (pa-tui `osc52.rs`, `clipboard.rs`, `/copy`): a copy is an
# OSC 52 request written with the next frame (the run loop's [:terminal
# bytes] effect), which the terminal (or a tmux with `set-clipboard on`)
# turns into a clipboard write. No terminal protocol confirms it reached the
# user's clipboard, so the chat says it was requested.

(import ./commands :as commands)
(import ./chat :as chat)

(def max-encoded-length
  "The longest base64 payload a request carries; a larger copy is refused rather than flood the terminal."
  100000)

(def requested-text "Clipboard request sent; paste in the local terminal to verify delivery")

(def- alphabet "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")

(defn base64
  "`bytes` in standard base64 with padding."
  [bytes]
  (def out @"")
  (def n (length bytes))
  (loop [i :range [0 n 3]]
    (def b0 (bytes i))
    (def b1 (get bytes (+ i 1) 0))
    (def b2 (get bytes (+ i 2) 0))
    (def v (bor (blshift b0 16) (blshift b1 8) b2))
    (buffer/push-byte out (alphabet (band 63 (brshift v 18))) (alphabet (band 63 (brshift v 12))))
    (buffer/push-byte out (if (< (+ i 1) n) (alphabet (band 63 (brshift v 6))) 61))
    (buffer/push-byte out (if (< (+ i 2) n) (alphabet (band 63 v)) 61)))
  (string out))

(defn carries?
  "Whether `text` fits the cap, by its length alone (base64 is 4 characters per 3 bytes, rounded up)."
  [text]
  (<= (* 4 (math/ceil (/ (length text) 3))) max-encoded-length))

(defn osc52
  "The OSC 52 clipboard request for `text`, or nil when it is over the cap."
  [text]
  (when (carries? text) (string "\e]52;c;" (base64 text) "\a")))

(defn copy
  ```Request a clipboard write of `text` from `app`: the request rides the
  next frame; the chat says what happened.```
  [app text]
  (if-let [seq (osc52 text)]
    (do (array/push (app :effects) [:terminal seq])
      (chat/notice (app :chat) requested-text :dim))
    (chat/notice (app :chat) (string "Too large for the clipboard request (" (length text) " bytes)") :error)))

(commands/define "copy"
  {:usage "/copy" :doc "copy the last agent message to the clipboard"
   :to (fn [_ _]
         {:local (fn [app]
                   (def last-reply (find |(= ($ :kind) :assistant) (reverse (get-in app [:chat :entries]))))
                   (def text (string/trim (get last-reply :text "")))
                   (if (empty? text)
                     (chat/notice (app :chat) "No agent messages to copy yet." :error)
                     (copy app text)))})})
