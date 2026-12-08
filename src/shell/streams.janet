# The built-in shell's streams: what a command reads from and writes to.
#
# An input is a table with :read (fn [] chunk-or-nil) and the :pending text a
# line reader put back; an output is a table with :write (fn [s]) and :close.
# A pipe is a channel between two fibers: its writer blocks while the reader
# is behind, and a write after the reader has gone raises `epipe`, which ends
# the writing command as SIGPIPE ends a program (status 141).

(def epipe "The error a write to a pipe whose reader has gone raises." :shell/epipe)
(def pipe-chunks "Chunks a pipe holds before its writer waits." 16)

(defn input-of-string
  "An input that reads `s` once."
  [s]
  (var left s)
  @{:pending @"" :read (fn [] (def r left) (set left nil) (if (= r "") nil r))})

(def- no-input-read (fn [] nil))
(defn no-input "An input at end of file." [] @{:pending @"" :read no-input-read})

(defn read-chunk
  "The next chunk of `in` (its pending text first), nil at end of file."
  [in]
  (if (empty? (in :pending))
    ((in :read))
    (let [s (string (in :pending))] (buffer/clear (in :pending)) s)))

(defn read-all
  "The rest of `in` as a string."
  [in]
  (def buf @"")
  (while (def c (read-chunk in)) (buffer/push buf c))
  (string buf))

(defn read-line
  "The next line of `in` without its newline, nil at end of file; a last
  line without a newline is still a line."
  [in]
  (def buf (in :pending))
  (var nl (string/find "\n" buf))
  (var eof false)
  (while (and (nil? nl) (not eof))
    (if-let [c ((in :read))]
      (do (buffer/push buf c) (set nl (string/find "\n" buf)))
      (set eof true)))
  (cond
    nl (let [line (string/slice buf 0 nl) rest (buffer/slice buf (inc nl))]
         (buffer/clear buf) (buffer/push buf rest) line)
    (empty? buf) nil
    (let [line (string buf)] (buffer/clear buf) line)))

(defn lines
  "Every line left in `in`."
  [in]
  (def out @[])
  (while (def l (read-line in)) (array/push out l))
  out)

(defn pipe
  "A connected [input output] pair."
  []
  (def ch (ev/chan pipe-chunks))
  [@{:pending @""
     :read (fn [] (ev/take ch))
     :close (fn [] (ev/chan-close ch))}
   @{:write (fn [s]
              (unless (empty? s)
                (when (try (do (ev/give ch (string s)) false) ([_] true))
                  (error epipe))))
     :close (fn [] (ev/chan-close ch))}])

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
