# The clipboard (pa-tui `osc52.rs`, `clipboard.rs`, `/copy`): a copy goes
# first to a clipboard program of the machine (`helpers`: pbcopy, Termux's,
# wl-copy, xclip, xsel), run off the paint path by the run loop's
# [:clipboard text programs] effect, each given 5 s; one that takes the text
# confirms the copy (`done`). Otherwise, or in an ssh or mosh session (where
# those programs would fill the wrong machine's clipboard), it is an OSC 52
# request written with the next frame (the run loop's [:terminal bytes]
# effect), which the terminal (or a tmux with `set-clipboard on`) turns into
# a clipboard write. No terminal protocol confirms it reached the user's
# clipboard, so the chat says it was requested.

(import ./commands :as commands)
(import ./chat :as chat)
(import ../kernel/processes :as processes)
(import ../std/deadline :as deadline)

(def max-encoded-length
  "The longest base64 payload a request carries; a larger copy is refused rather than flood the terminal."
  100000)

(def requested-text "Clipboard request sent; paste in the local terminal to verify delivery")

(def oversized-remote-text
  "What a remote session's copy too large for OSC 52 says when the remote machine's clipboard took it."
  "Payload too large for terminal forwarding; copied to the remote machine's clipboard instead")

(def helper-timeout "The seconds a clipboard program has before it is killed and the copy goes on without it." 5)

(defn remote?
  "Whether environment `env` is an ssh or mosh session (the machine's clipboard is not the user's)."
  [env]
  (some |(get env $) ["SSH_CONNECTION" "SSH_CLIENT" "MOSH_CONNECTION"]))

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

(defn osc52
  ```The OSC 52 clipboard request for `text`, or nil when it is over the cap
  (judged by its length alone: base64 is 4 characters per 3 bytes, rounded
  up).```
  [text]
  (when (<= (* 4 (math/ceil (/ (length text) 3))) max-encoded-length) (string "\e]52;c;" (base64 text) "\a")))

(defn helpers
  ```The clipboard programs to try, in order, for `text` in environment
  `env` on `os` (os/which's answer): pa-tui's chain. None in a remote
  session while the text fits an OSC 52 request.```
  [text env os]
  (def x11 [["xclip" "-selection" "clipboard"] ["xsel" "--clipboard" "--input"]])
  (cond
    (and (remote? env) (osc52 text)) []
    (= os :macos) [["pbcopy"]]
    [;(if (get env "TERMUX_VERSION") [["termux-clipboard-set"]] [])
     ;(cond
        (get env "WAYLAND_DISPLAY")
        [["wl-copy"] ;(if (get env "DISPLAY") x11 [])]
        (get env "DISPLAY") x11
        [])]))

(defn- request [app text]
  (if-let [seq (osc52 text)]
    (do (array/push (app :effects) [:terminal seq])
      (chat/notice (app :chat) requested-text :dim))
    (chat/notice (app :chat) (string "Too large for the clipboard request (" (length text) " bytes)") :error)))

(defn copy
  ```Copy `text` from `app`: through a clipboard program where the machine
  has one (`helpers`; `done` reports it), else as an OSC 52 request riding
  the next frame; the chat says what happened.```
  [app text]
  (def programs (helpers text (or (get-in app [:info :env]) {}) (os/which)))
  (if (empty? programs)
    (request app text)
    (array/push (app :effects) [:clipboard text programs])))

(defn done
  ```The clipboard programs' answer for `text`: `tool`, the program that took
  it, or nil, when the copy goes on as an OSC 52 request.```
  [app text tool]
  (cond
    (nil? tool) (request app text)
    (remote? (or (get-in app [:info :env]) {})) (chat/notice (app :chat) oversized-remote-text :warning)
    (chat/notice (app :chat) (string "Copied to clipboard via " tool) :dim)))

(defn pipe-to
  ```Run clipboard program `argv` with `text` on its stdin (on the calling
  fiber): true when it took the text and exited 0 within `timeout` seconds
  (default `helper-timeout`). One that does not finish is killed and
  reaped; one that cannot start is false.```
  [argv text &named timeout]
  (def null (file/open "/dev/null" :w))
  (def [started p] (protect (os/spawn argv :p {:in :pipe :out null :err null})))
  (defer (file/close null)
    (if (not started)
      false
      (do
        # The wait runs on a fiber of its own for the program's whole life: a
        # wait the deadline cancelled could not be waited again.
        (def exited (ev/chan 1))
        (ev/go (fn [] (ev/give exited (os/proc-wait p))) nil (ev/chan 1))
        (def [ok r] (protect (deadline/within (or timeout helper-timeout)
                                              (fn []
                                                (ev/write (p :in) text)
                                                (:close (p :in))
                                                (ev/take exited)))))
        (def code (if (and ok (not= r :timed-out))
                    r
                    (do (processes/signal-child p :kill) (ev/take exited) nil)))
        (os/proc-close p)
        (= 0 code)))))

(commands/define "copy"
  {:usage "/copy" :doc "copy the last agent message to the clipboard"
   :to (fn [_ _]
         {:local (fn [app]
                   (def last-reply (find |(= ($ :kind) :assistant) (reverse (get-in app [:chat :entries]))))
                   (def text (string/trim (get last-reply :text "")))
                   (if (empty? text)
                     (chat/notice (app :chat) "No agent messages to copy yet." :error)
                     (copy app text)))})})
