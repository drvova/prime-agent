# A crash-safe append-only store: streams (append, read in order, drop) and
# keys (put, get, delete), all kept as records in one write-ahead log file.
#
# A stream's values are numbered from 0 in the order they were appended;
# `trim-stream` drops its oldest values and the numbering goes on (the
# stream keeps its base, the count dropped), so a reader that numbers
# values by sequence never sees one renumbered.
#
# Record framing:  "R" <8 hex length> <8 hex CRC-32> <JSON payload> "\n"
# An append may carry the time it was written (`:t`, microseconds since
# the epoch): the stream's modification time (`stream-modified`), as a
# file's mtime is, kept through compaction as a `time` record.
# Every write is appended through an O_SYNC descriptor, so a write that
# returned is on disk. Opening scans the log; a torn or corrupt record (a
# crash mid-write) ends the scan and the file is cut back to the last good
# record, so the store always reopens to a consistent prefix. `compact`
# rewrites the live records to a new file and renames it into place
# (rename is atomic), dropping overwritten and deleted keys.
#
# One process writes a store; sessions take a lease (src/session.janet)
# before writing theirs.

(import ./std/json :as json)

# ------------------------------------------------------------------
# CRC-32 (IEEE 802.3). Janet's bitwise operators work on signed 32-bit
# integers, so the register is kept signed (-1 is 0xFFFFFFFF) and made
# unsigned at the end.

(def- crc-table
  (do
    (def t (array/new 256))
    (for n 0 256
      (var c n)
      (for _ 0 8
        (set c (if (= 1 (band c 1)) (bxor -306674912 (band (brshift c 1) 0x7FFFFFFF)) (band (brshift c 1) 0x7FFFFFFF))))
      (array/push t c))
    t))

(defn crc32
  "CRC-32 of a byte sequence, as a non-negative integer."
  [bytes]
  (var c -1)
  (each b bytes
    (set c (bxor (crc-table (band (bxor c b) 0xFF)) (band (brshift c 8) 0xFFFFFF))))
  (def r (bnot c))
  (if (neg? r) (+ r 4294967296) r))

(defn- hex8 [n] (string/format "%08x" n))

(defn frame
  "Frame one payload string as a log record."
  [payload]
  (string "R" (hex8 (length payload)) (hex8 (crc32 payload)) payload "\n"))

(defn scan
  ```Read records from log text. Returns [payloads good-length]: the payloads
  of the valid prefix and the byte length it covers.```
  [text]
  (def out @[])
  (var pos 0)
  (var ok true)
  (while (and ok (< pos (length text)))
    (if (and (<= (+ pos 18) (length text)) (= (text pos) 82))
      (let [n (scan-number (string/slice text (+ pos 1) (+ pos 9)) 16)
            crc (scan-number (string/slice text (+ pos 9) (+ pos 17)) 16)
            start (+ pos 17)
            end (+ start (or n 0))]
        (if (and n crc (<= (inc end) (length text)) (= (text end) 10))
          (let [payload (string/slice text start end)]
            (if (= crc (crc32 payload))
              (do (array/push out payload) (set pos (inc end)))
              (set ok false)))
          (set ok false)))
      (set ok false)))
  [out pos])

# ------------------------------------------------------------------
# The store

(defn- apply-record [st rec]
  (case (rec :op)
    "append" (do
               (unless (get-in st [:streams (rec :s)]) (put (st :streams) (rec :s) @[]))
               (array/push (get-in st [:streams (rec :s)]) (rec :v))
               (when-let [t (rec :t)] (put (st :times) (rec :s) t)))
    "time" (put (st :times) (rec :s) (rec :t))
    "put" (put (st :keys) (rec :k) (rec :v))
    "del" (put (st :keys) (rec :k) nil)
    "drop" (do (put (st :streams) (rec :s) nil) (put (st :bases) (rec :s) nil) (put (st :times) (rec :s) nil))
    # The oldest n values go; `base` (written by compact) restores the count.
    "trim" (let [xs (get-in st [:streams (rec :s)] @[])
                 n (min (rec :n) (length xs))]
             (array/remove xs 0 n)
             (put (st :bases) (rec :s) (+ n (get-in st [:bases (rec :s)] 0))))
    "base" (put (st :bases) (rec :s) (rec :n))
    (errorf "log: unknown record op %v" (rec :op))))

(defn open
  ```Open (or create) the store at `path`. Repairs a torn tail. Returns the
  store; it keeps its contents in memory and appends every change.```
  [path]
  (def text (if (os/stat path) (slurp path) ""))
  (def [payloads good] (scan text))
  (when (< good (length text))
    # Cut the torn tail so new records follow the last good one: write the
    # good prefix beside the log and rename it over (atomic), keeping the
    # damaged original as <path>.torn for inspection.
    (def tmp (string path ".repair"))
    (def f (os/open tmp :wctx))
    (ev/write f (string/slice text 0 good))
    (ev/close f)
    (spit (string path ".torn") (string/slice text good))
    (os/rename tmp path))
  (def st @{:path path :streams @{} :bases @{} :times @{} :keys @{} :records 0 :repaired (- (length text) good)})
  (each p payloads
    (apply-record st (json/decode p))
    (update st :records inc))
  (put st :fd (os/open path :wcax))
  st)

(defn- write-record [st rec]
  (def payload (json/encode-string rec))
  (ev/write (st :fd) (frame payload))
  (apply-record st (json/decode payload))
  (update st :records inc))

(defn stream-base
  "How many of stream `s`'s oldest values were trimmed (the sequence number of its first kept value)."
  [st s]
  (get-in st [:bases s] 0))

(defn stream-length
  "The count of values ever appended to stream `s` (its next sequence number), without copying it."
  [st s]
  (+ (stream-base st s) (length (get-in st [:streams s] []))))

(defn append
  ```Append `value` (JSON data) to stream `s`; returns its sequence number
  (0-based). With `at` (microseconds since the epoch), the stream's
  modification time becomes it.```
  [st s value &opt at]
  (write-record st (if at {:op "append" :s s :v value :t at} {:op "append" :s s :v value}))
  (dec (stream-length st s)))

(defn read-stream
  ```The values of stream `s` with sequence numbers from `from` (default 0)
  up to, not including, `to` (default the end); only that range is copied.
  Trimmed values are gone: the range starts at the oldest kept one.```
  [st s &opt from to]
  (def xs (get-in st [:streams s] @[]))
  (def base (stream-base st s))
  (def start (min (length xs) (max 0 (- (or from 0) base))))
  (array/slice xs start (max start (min (length xs) (- (or to (+ base (length xs))) base)))))

(defn stream-modified
  "When stream `s` was last appended to with a time (microseconds since the epoch), or nil."
  [st s]
  (get-in st [:times s]))

(defn trim-stream
  "Drop the oldest `n` values of stream `s`; later values keep their sequence numbers."
  [st s n]
  (when (pos? n) (write-record st {:op "trim" :s s :n n}))
  nil)

(defn put-key "Set key `k` to `value`." [st k value] (write-record st {:op "put" :k k :v value}) value)
(defn get-key "The value of key `k`, or `dflt`." [st k &opt dflt] (get-in st [:keys k] dflt))
(defn delete-key "Remove key `k`." [st k] (write-record st {:op "del" :k k}) nil)

(defn drop-stream
  "Remove stream `s` and every value in it (compaction then leaves it out)."
  [st s]
  (write-record st {:op "drop" :s s})
  nil)

(defn keys-with-prefix
  "Keys starting with `prefix`, sorted."
  [st prefix]
  (sort (filter |(string/has-prefix? prefix $) (keys (st :keys)))))

(defn streams-with-prefix
  "Stream names starting with `prefix`, sorted."
  [st prefix]
  (sort (filter |(string/has-prefix? prefix $) (keys (st :streams)))))

(defn live-records
  "The records a compacted log would hold (its `:records` counts every record written)."
  [st]
  (+ (sum (map length (values (st :streams)))) (length (st :keys)) (count pos? (values (st :bases))) (length (st :times))))

(defn compact
  "Rewrite the log with only live records, atomically."
  [st]
  (def tmp (string (st :path) ".compact"))
  (def buf @"")
  (each s (sort (keys (st :streams)))
    (def base (stream-base st s))
    (when (pos? base) (buffer/push buf (frame (json/encode-string {:op "base" :s s :n base}))))
    (each v (get-in st [:streams s])
      (buffer/push buf (frame (json/encode-string {:op "append" :s s :v v}))))
    (when-let [t (get-in st [:times s])] (buffer/push buf (frame (json/encode-string {:op "time" :s s :t t})))))
  (each k (sort (keys (st :keys)))
    (buffer/push buf (frame (json/encode-string {:op "put" :k k :v (get-in st [:keys k])}))))
  (def f (os/open tmp :wctx))
  (ev/write f buf)
  (ev/close f)
  (os/rename tmp (st :path))
  (ev/close (st :fd))
  (put st :fd (os/open (st :path) :wcax))
  (put st :records (live-records st))
  st)

(defn close "Close the store's file." [st] (ev/close (st :fd)))
