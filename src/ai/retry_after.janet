# A server's requested wait before a retry (pa-ai utils_inner/http_retry):
# the `retry-after-ms` and `retry-after` headers (seconds or an HTTP date),
# and for a 429 without them the common `x-ratelimit-reset*` headers (a
# Go-style duration, plain seconds, an epoch timestamp, or an RFC 3339
# instant), the latest reset winning. Header names are lower case, as
# std/http reads them.

(defn- days-from-civil [y m d]
  (def y (if (<= m 2) (dec y) y))
  (def era (math/floor (/ (if (>= y 0) y (- y 399)) 400)))
  (def yoe (- y (* era 400)))
  (def mp (% (+ m 9) 12))
  (def doy (+ (math/floor (/ (+ (* 153 mp) 2) 5)) d -1))
  (def doe (+ (* yoe 365) (math/floor (/ yoe 4)) (- (math/floor (/ yoe 100))) doy))
  (+ (* era 146097) doe -719468))

(def- months ["jan" "feb" "mar" "apr" "may" "jun" "jul" "aug" "sep" "oct" "nov" "dec"])

(defn- non-negative [s]
  (def n (scan-number (string/trim s)))
  (when (and (number? n) (>= n 0) (< n math/inf)) n))

(defn- http-date-ms
  "An IMF-fixdate (`Sun, 06 Nov 1994 08:49:37 GMT`) in epoch milliseconds."
  [raw]
  (def parts (filter |(not (empty? $)) (string/split " " raw)))
  (when (>= (length parts) 6)
    (def day (scan-number (parts 1)))
    (def month (when-let [i (index-of (string/ascii-lower (parts 2)) months)] (inc i)))
    (def year (scan-number (parts 3)))
    (def clock (map scan-number (string/split ":" (parts 4))))
    (when (and day month year (>= (length clock) 3) (all number? clock))
      (* 1000 (+ (* 86400 (days-from-civil year month day))
                 (* 3600 (clock 0)) (* 60 (clock 1)) (clock 2))))))

(defn- duration-ms
  "A Go-style duration (`1h2m3.5s`, `250ms`, `6m0s`) in milliseconds."
  [raw]
  (def parts (peg/match ~(* (some (* (<- (some (+ (range "09") "."))) (<- (+ "ms" "h" "m" "s")))) -1) raw))
  (when parts
    (var total 0)
    (var ok true)
    (each [amount unit] (partition 2 parts)
      (def n (scan-number amount))
      (if n
        (+= total (* n ({"h" 3600000 "m" 60000 "s" 1000 "ms" 1} unit)))
        (set ok false)))
    (when ok (math/floor total))))

(defn- rfc3339-ms
  "An RFC 3339 instant (`2026-11-19T12:00:30Z`, fractions and offsets allowed) in epoch milliseconds."
  [raw]
  (when-let [[y mo d h mi s zone]
             (peg/match ~(* (number (4 (range "09"))) "-" (number (2 (range "09"))) "-" (number (2 (range "09")))
                            (set "Tt") (number (2 (range "09"))) ":" (number (2 (range "09"))) ":"
                            (number (* (some (range "09")) (? (* "." (some (range "09"))))))
                            (+ (* (set "Zz") (constant 0))
                               (cmt (* (<- (set "+-")) (number (2 (range "09"))) ":" (number (2 (range "09"))))
                                    ,(fn [sign hh mm] (* (if (= sign "-") -1 1) (+ (* hh 3600) (* mm 60))))))
                            -1)
                       raw)]
    (+ (* 1000 (- (+ (* 86400 (days-from-civil y mo d)) (* 3600 h) (* 60 mi)) zone))
       (math/round (* 1000 s)))))

(defn reset-ms
  ```One rate-limit reset value as a millisecond wait from `now-ms`: a
  duration, plain seconds, an epoch timestamp (at or above 10^12 epoch
  milliseconds, at or above 10^9 epoch seconds), or an RFC 3339 instant.```
  [raw now-ms]
  (def raw (string/trim raw))
  (if-let [n (scan-number raw)]
    (when (and (>= n 0) (< n math/inf))
      (cond
        (>= n 1e12) (max 0 (- (math/floor n) now-ms))
        (>= n 1e9) (max 0 (- (math/floor (* n 1000)) now-ms))
        (math/floor (* n 1000))))
    (or (duration-ms raw)
        (when-let [at (rfc3339-ms raw)] (max 0 (- at now-ms))))))

(defn wait-ms
  ```The wait a response's `headers` ask for, in milliseconds, or nil:
  `retry-after-ms`, then `retry-after` (seconds or an HTTP date, the wait
  to it from `now-ms`), then for a 429 the latest `x-ratelimit-reset*`.```
  [headers status now-ms]
  (or (when-let [v (headers "retry-after-ms")] (when-let [n (non-negative v)] (math/floor n)))
      (when-let [v (headers "retry-after")]
        (if-let [n (non-negative v)]
          (math/floor (* n 1000))
          (when-let [at (http-date-ms v)] (max 0 (- at now-ms)))))
      (when (= status 429)
        (def resets (keep |(when-let [v (headers $)] (reset-ms v now-ms))
                          ["x-ratelimit-reset" "x-ratelimit-reset-requests" "x-ratelimit-reset-tokens"]))
        (unless (empty? resets) (max ;resets)))))
