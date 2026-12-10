# Request-view thinning of aged cell results (pa-core
# session_engine/context_thinning): under context pressure the request
# replays old, large `eval` results as a short preview of their most
# informative lines (src/spill_preview.janet, within a 240+120-character
# head and tail's budget; past 2 MiB that head and tail) and a one-line pointer to the whole text in the session's spill store. The conversation
# keeps every result whole; only the copy sent to the provider thins.
#
# - Append-only between crossings. A provider's prompt cache reuses a prefix
#   only while its bytes are unchanged, so the view never rewrites what an
#   earlier request sent except at a crossing: a request whose estimated
#   view (after the thinning in force) reaches the threshold thins every
#   round but the newest :keep-recent-rounds at once, and later requests
#   only append until the view grows back to it. The boundary is replayed
#   from the history at each request, so the view is a pure function of the
#   history and the settings.
# - Protected results. The newest rounds are never thinned at a crossing,
#   except a superseded read: a result in a protected round other than the
#   newest whose every file (the literal `fs-read` paths of its cell) was
#   read again by a later result before the crossing, and that wrote nothing
#   and did not fail.
# - Recall. The pointer is the spill store's content handle, read back with
#   `output-read`; the store's write is queued off the request path.

(import ../spill :as spill)
(import ../spill_preview :as spill-preview)
(import ../preview_noise :as preview-noise)
(import ./compaction-files :as compaction-files)

(def defaults
  "The thinning settings when unset (the `contextThinning` block; off unless enabled)."
  {:enabled false :threshold-percent 65 :ceiling-tokens 160000 :keep-recent-rounds 8 :min-chars 600})

(def- marker-chars 200)
(def- head-chars 240)
(def- tail-chars 120)
(def- image-chars 4800)

(defn resolve
  "The settings from a `contextThinning` block (camelCase keys); an unset or out-of-range field takes its default."
  [raw]
  (def r (or raw {}))
  {:enabled (if (nil? (r :enabled)) (defaults :enabled) (r :enabled))
   :threshold-percent (let [p (r :thresholdPercent)] (if (and (number? p) (>= p 0) (< p math/inf)) p (defaults :threshold-percent)))
   :ceiling-tokens (get r :ceilingTokens (defaults :ceiling-tokens))
   :keep-recent-rounds (get r :keepRecentRounds (defaults :keep-recent-rounds))
   :min-chars (get r :minChars (defaults :min-chars))})

(defn- chars
  "The UTF-8 characters of `text`."
  [text]
  (count |(not= 0x80 (band $ 0xC0)) text))

(def- max-preview-bytes
  "A result larger than this keeps the plain head and tail cut: a preview's selection reads the whole text."
  (* 2 1024 1024))

(def- previews
  ```Each thinned text's preview while the text lives (weak keys): every
  request rebuilds its view from the same old results, and a preview reads
  its whole text.```
  (table/weak-keys 64))

(defn- char-offset
  "The byte offset of `text`'s `n`th character (its length when past the end)."
  [text n]
  (var seen 0)
  (var at 0)
  (while (and (< at (length text)) (or (< seen n) (= 0x80 (band (text at) 0xC0))))
    (when (not= 0x80 (band (text at) 0xC0)) (++ seen))
    (++ at))
  at)

(defn- message-chars [m]
  (+ (chars (get m :text ""))
     # A call counts its tool's name and its JSON arguments.
     (sum (map |(+ 4 (chars (string/format "{\"code\":%j}" ($ :code)))) (get m :calls [])))
     (* image-chars (length (get m :images [])))))

(defn thin
  ```The request view of `messages` for a `window`-token model:
  {:messages view :thinned n :chars-saved n}. `spill-dir` is the store
  thinned texts are paged out to; `noise`, the session's noise learner
  (src/preview_noise.janet), folds the project's learned noise lines of
  `eval` results.```
  [messages window settings spill-dir &opt noise]
  (def unchanged {:messages messages :thinned 0 :chars-saved 0})
  (def threshold-tokens
    (let [share (* window (/ (settings :threshold-percent) 100))]
      (if (zero? (settings :ceiling-tokens)) share (min share (settings :ceiling-tokens)))))
  (if (or (not (settings :enabled)) (zero? window)
          (< (math/ceil (/ (sum (map message-chars messages)) 4)) threshold-tokens))
    unchanged
    (do
      (def threshold-chars (* 4 threshold-tokens))
      (def keep (max 1 (settings :keep-recent-rounds)))
      (def floor (max (settings :min-chars) (+ head-chars tail-chars)))
      (def round-of @{})
      (def code-of @{})
      (def savings @[])
      (var boundary 0)
      (var view-chars 0)
      (def reads @[])
      (def last-read @{})
      (var seen 0)
      (def superseded @{})
      (each m [;messages nil]
        (when (and (or (nil? m) (= (m :role) :assistant)) (>= view-chars threshold-chars))
          (def next (max 0 (- (length savings) keep)))
          (when (> next boundary)
            (-= view-chars (sum (slice savings boundary next)))
            (set boundary next)
            (def newest (dec (length savings)))
            (each r reads
              (when (and (>= (r :round) boundary) (< (r :round) newest)
                         (all |(> (get last-read $ -1) (r :ordinal)) (r :paths))
                         (not (superseded (r :id))))
                (put superseded (r :id) true)
                (-= view-chars (r :saving))
                (update savings (r :round) - (r :saving))))))
        (when m
          (+= view-chars (message-chars m))
          (case (m :role)
            :assistant (unless (empty? (get m :calls []))
                         (each c (m :calls) (put round-of (c :id) (length savings)) (put code-of (c :id) (c :code)))
                         (array/push savings 0))
            :tool (when-let [round (round-of (m :id))]
                    (def n (chars (get m :text "")))
                    (def saving (if (> n floor) (max 0 (- n head-chars tail-chars marker-chars)) 0))
                    (update savings round + saving)
                    (def [paths writes] (compaction-files/cell-files (get code-of (m :id) "")))
                    (each p paths (put last-read p seen))
                    (when (and (pos? saving) (not (empty? paths)) (empty? writes) (not (m :error)))
                      (array/push reads {:id (m :id) :round round :ordinal seen :paths paths :saving saving}))
                    (++ seen)))))
      (if (zero? boundary)
        unchanged
        (do
          (var thinned 0)
          (var saved 0)
          (def view
            (map (fn [m]
                   (def text (get m :text ""))
                   (def total (chars text))
                   (if (and (= (m :role) :tool) (> total floor)
                            (or (superseded (m :id)) (< (get round-of (m :id) math/inf) boundary)))
                     # The result's most informative lines, within the head
                     # and tail's budget, then its handle (a result over the
                     # floor never fits that budget whole); one past
                     # max-preview-bytes its head, its handle and its tail.
                     (let [marker (spill/thinned-marker text total)
                           out (if (> (length text) max-preview-bytes)
                                 (string (string/slice text 0 (char-offset text head-chars)) "\n" marker "\n"
                                         (string/slice text (char-offset text (- total tail-chars))))
                                 (let [preview (if noise
                                                 (preview-noise/preview noise text (+ head-chars tail-chars) "eval")
                                                 (or (previews text) (spill-preview/build text (+ head-chars tail-chars))))]
                                   (unless noise (put previews text preview))
                                   (string preview "\n" marker)))
                           kept (chars out)]
                       (if (>= kept total)
                         m
                         (do
                           # The whole text is paged out off the request path.
                           (ev/spawn (spill/spill spill-dir text))
                           (++ thinned)
                           (+= saved (- total kept))
                           (merge m {:text out}))))
                     m))
                 messages))
          {:messages view :thinned thinned :chars-saved saved})))))
