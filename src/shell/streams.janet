# The built-in shell's streams: what a command reads from and writes to.
#
# An input is a table with :read (fn [] chunk-or-nil) and the :pending text
# a line reader left, read from its offset :pos; an output is a table with
# :write (fn [s]) and :close.

# A pipe is a channel between two fibers: its writer blocks while the reader
# is behind, and a write after the reader has gone raises `epipe`, which ends
# the writing command as SIGPIPE ends a program (status 141).

(def epipe "The error a write to a pipe whose reader has gone raises." :shell/epipe)
(def pipe-chunks "Chunks a pipe holds before its writer waits." 16)

(defn input-of-string
  "An input that reads `s` once."
  [s]
  (var left s)
  @{:pending @"" :pos 0 :read (fn [] (def r left) (set left nil) (if (= r "") nil r))})

(def- no-input-read (fn [] nil))
(defn no-input "An input at end of file." [] @{:pending @"" :pos 0 :read no-input-read})

(defn read-chunk
  "The next chunk of `in` (what a line reader left first), nil at end of file."
  [in]
  (def buf (in :pending))
  (if (>= (in :pos) (length buf))
    (do (buffer/clear buf) (put in :pos 0) ((in :read)))
    (let [s (string/slice buf (in :pos))] (buffer/clear buf) (put in :pos 0) s)))

(defn read-all
  "The rest of `in` as a string."
  [in]
  (def buf @"")
  (while (def c (read-chunk in)) (buffer/push buf c))
  (string buf))

(defn read-line-raw
  ```The next line of `in` as [text terminated?] (its newline, or the
  one-byte `delim`, left out), nil at end of file. What follows the line
  stays in the input's buffer, read from an offset, so a chunk of many
  lines is not copied per line.```
  [in &opt delim]
  (def delim (or delim "\n"))
  (def buf (in :pending))
  (var pos (in :pos))
  (var nl (string/find delim buf pos))
  (var eof false)
  (while (and (nil? nl) (not eof))
    (if-let [c ((in :read))]
      (do
        # Drop what was read before appending, so the buffer holds one line's worth.
        (when (pos? pos)
          (def rest (buffer/slice buf pos))
          (buffer/clear buf) (buffer/push buf rest) (set pos 0))
        (def from (length buf))
        (buffer/push buf c)
        (set nl (string/find delim buf from)))
      (set eof true)))
  (cond
    nl (let [line (string/slice buf pos nl)] (put in :pos (inc nl)) [line true])
    (>= pos (length buf)) (do (buffer/clear buf) (put in :pos 0) nil)
    (let [line (string/slice buf pos)] (buffer/clear buf) (put in :pos 0) [line false])))

(defn read-line
  "The next line of `in` without its newline, nil at end of file; a last
  line without a newline is still a line."
  [in]
  (when-let [[line] (read-line-raw in)] line))

(defn lines
  "Every line left in `in`."
  [in]
  (def out @[])
  (while (def l (read-line in)) (array/push out l))
  out)

(defn pipe
  ```A connected [input output] pair. The writer's close sends an end mark
  (closing the channel would drop what it still holds); the reader's close
  closes the channel, so the writer's next write raises `epipe`.```
  []
  (def ch (ev/chan pipe-chunks))
  (var at-end false)
  [@{:pending @"" :pos 0
     :read (fn [] (unless at-end
                    (def c (ev/take ch))
                    (if (or (nil? c) (= c :eof)) (do (set at-end true) nil) c)))
     :close (fn [] (set at-end true) (ev/chan-close ch))}
   @{:write (fn [s]
              (unless (empty? s)
                (when (try (do (ev/give ch (string s)) false) ([_] true))
                  (error epipe))))
     :close (fn [] (try (ev/give ch :eof) ([_] nil)))}])

(defn buffer-output
  ```An output into a buffer kept up to `limit` bytes; (o :dropped) counts
  what did not fit.```
  [limit]
  (def o @{:buf @"" :dropped 0})
  (put o :write (fn [s]
                  (def room (- limit (length (o :buf))))
                  (if (>= room (length s))
                    (buffer/push (o :buf) s)
                    (do (when (pos? room) (buffer/push (o :buf) (string/slice s 0 room)))
                      (put o :dropped (+ (o :dropped) (- (length s) (max room 0))))))))
  (put o :close (fn [] nil))
  o)

(defn file-output
  "An output to the open file `f`, closed with it."
  [f]
  @{:write (fn [s] (file/write f s)) :close (fn [] (file/close f))})

(def- null-write (fn [s] nil))
(defn null-output "An output that keeps nothing." [] @{:write null-write :close (fn [] nil)})

(defn write [out & xs] ((out :write) (string ;xs)))
