# Paged-out cell output: a session's content-addressed spill store.
#
# Ported from pa-core's `kernel/spill`. A cell's text over the transcript cap
# is not lost: the whole text is written under `<dir>/<id>.txt` and the
# conversation carries a preview (its head and tail) with a handle
# `[out:<id> · N chars · L lines · M chars not shown]`. The handle names the
# text by its content, so the same output always gets the same handle; the
# kernel's `output-read` reads it back by lines or with a pattern. Stored
# bytes stay under the store's cap by evicting the oldest files first.

(import ./log :as log)

(def transcript-cap "Characters of one cell's text the conversation keeps." 16000)
(def store-cap "Bytes one session's store keeps before evicting." (* 64 1024 1024))
(def handle-prefix "Every handle starts with this." "out:")

(defn id-of
  "The id a text is stored under: its content's hash, so the same text always has the same handle."
  [text]
  # Two independent 32-bit checksums: the text and its reverse.
  (def a (% (log/crc32 text) 0x10000000))
  (def b (% (log/crc32 (string/reverse text)) 0x10000000))
  (string/slice (string/format "%07x%07x" a b) 0 10))

(defn- ensure-dir [dir]
  (def parts (filter |(not= $ "") (string/split "/" dir)))
  (var at "")
  (each p parts (set at (string at "/" p)) (unless (os/stat at) (os/mkdir at))))

(defn- evict [dir]
  (def files (seq [f :in (os/dir dir) :when (string/has-suffix? ".txt" f)]
               (def st (os/stat (string dir "/" f)))
               [f (st :size) (st :modified)]))
  (var total (sum (map |($ 1) files)))
  (each [f size] (sort-by |($ 2) files)
    (when (<= total store-cap) (break))
    (os/rm (string dir "/" f))
    (-= total size)))

(defn spill
  "Store `text` in the store at `dir`; returns its id."
  [dir text]
  (def id (id-of text))
  (def path (string dir "/" id ".txt"))
  (unless (os/stat path)
    (ensure-dir dir)
    (def tmp (string path ".tmp"))
    (spit tmp text)
    (os/rename tmp path)
    (evict dir))
  id)

(defn- line-count [s] (inc (length (string/find-all "\n" s))))

(defn- group [n]
  # 1234567 -> "1,234,567"
  (def s (string n))
  (def out @"")
  (eachp [i c] s
    (when (and (pos? i) (zero? (% (- (length s) i) 3))) (buffer/push out ","))
    (buffer/push-byte out c))
  (string out))

(defn cut
  ```The text the conversation keeps for `text`: itself when it fits the cap,
  else its head and tail around a handle to the whole, spilled to `dir`.```
  [dir text &opt cap]
  (def cap (or cap transcript-cap))
  (if (<= (length text) cap)
    text
    (let [id (try (spill dir text) ([_] nil))
          head (string/slice text 0 (math/floor (/ (* cap 2) 3)))
          tail (string/slice text (- (length text) (math/floor (/ cap 3))))
          hidden (- (length text) (length head) (length tail))
          marker (if id
                   (string/format "[%s%s · %s chars · %s lines · %s chars not shown; (output-read %j) reads it]"
                                  handle-prefix id (group (length text)) (group (line-count text)) (group hidden)
                                  (string handle-prefix id))
                   (string/format "[%s chars not shown; the output could not be stored]" (group hidden)))]
      (string head "\n" marker "\n" tail))))

(defn read-handle
  ```Read a spilled text back: lines :start..:start+:limit, or with :grep
  (a substring) the matching lines with their numbers.```
  [dir handle &named start limit grep]
  (def id (if (string/has-prefix? handle-prefix handle) (string/slice handle (length handle-prefix)) handle))
  (unless (peg/match ~(* (some (range "09" "af")) -1) id) (errorf "output-read: %s is not an output handle" handle))
  (def path (string dir "/" id ".txt"))
  (unless (os/stat path) (errorf "output-read: %s%s was evicted or never stored" handle-prefix id))
  (def lines (string/split "\n" (slurp path)))
  (if grep
    (string/join (take (or limit 200)
                       (seq [[i l] :pairs lines :when (string/find grep l)] (string (inc i) ": " l)))
                 "\n")
    (let [from (max 0 (dec (or start 1)))]
      (string/join (slice lines (min from (length lines)) (min (length lines) (+ from (or limit 200)))) "\n"))))

(defn thinned-marker
  "The pointer a request view's thinned copy of `text` carries in place of its middle."
  [text chars]
  (string/format "[%s%s · %s chars · %s lines · thinned from this request; output-read reads it whole]"
                 handle-prefix (id-of text) (group chars) (group (line-count text))))
