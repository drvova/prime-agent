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

(defn sse-feed [state chunk]
  (assert (string? chunk))
  (def out @[])
  (each byte chunk
    (def skip (and (state :skip-lf) (= byte 10)))
    (put state :skip-lf false)
    (unless skip
      (if (or (= byte 10) (= byte 13))
        (do
          (sse-line state out)
          (put state :skip-lf (= byte 13)))
        (do
          (assert (< (length (state :line)) (state :limit)) "SSE line too large")
          (buffer/push-byte (state :line) byte)))))
  out)
