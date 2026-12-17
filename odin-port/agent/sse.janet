# Incremental SSE framing, independent of JSON and provider dialect.
# Byte limits are parser limits, not a replacement for native transport limits.
(defn new-sse [limit]
  (assert (and (int? limit) (> limit 0)))
  @{:line @"" :data @"" :event "message" :has-data false
    :skip-lf false :limit limit})

(defn sse-line [state out]
  (def line (string (state :line)))
  (buffer/clear (state :line))
  (cond
    (= line "")
    (do
      (when (state :has-data)
        (array/push out {:event (state :event)
                         :data (string (state :data))}))
      (buffer/clear (state :data))
      (put state :has-data false)
      (put state :event "message"))
    (= (get line 0) 58) nil
    (do
      (def colon (string/find ":" line))
      (def field (if colon (string/slice line 0 colon) line))
      (def start (if colon (+ colon 1) (length line)))
      (def value (string/slice line
        (if (= (get line start) 32) (+ start 1) start)))
      (case field
        "data"
        (do
          (assert (<= (+ (length (state :data)) (length value)
                         (if (state :has-data) 1 0)) (state :limit))
                  "SSE event too large")
          (when (state :has-data) (buffer/push-string (state :data) "\n"))
          (buffer/push-string (state :data) value)
          (put state :has-data true))
        "event" (put state :event (if (= value "") "message" value))
        nil))))

# Position of the next CR or LF at or after start, or the chunk length.
(def- line-end (peg/compile ~(* (any (if-not (set "\r\n") 1)) ($))))

(defn sse-feed [state chunk]
  (assert (string? chunk))
  (def out @[])
  (def n (length chunk))
  (var i 0)
  # A CR ending the previous chunk already ended its line; a following LF is its pair.
  (when (and (state :skip-lf) (< 0 n) (= 10 (chunk 0))) (set i 1))
  (put state :skip-lf false)
  (while (< i n)
    (def eol (first (peg/match line-end chunk i)))
    (assert (<= (+ (length (state :line)) (- eol i)) (state :limit)) "SSE line too large")
    (buffer/push-string (state :line) (string/slice chunk i eol))
    (if (= eol n)
      (set i n)
      (do
        (sse-line state out)
        (def cr (= 13 (chunk eol)))
        (set i (+ eol 1))
        (when cr
          (cond
            (= i n) (put state :skip-lf true)
            (= 10 (chunk i)) (++ i))))))
  out)
