# The display transcript (`pa_core::session::display_transcript`): the rows
# an attach window and a transcript page serve, and where a page may be cut.
#
# A row is {:entryId :message}: a message row's message, a custom_message
# row as role "custom", a compaction as its "compactionSummary" message, a
# branch summary as "branchSummary". A page never starts at a tool result
# or a custom row, and never separates a tool call from its result.

(import ./transcript :as transcript)

(def- envelope-keys [:type :id :parentId :timestamp])

(defn row-message
  "A transcript row's display message, or nil for a row the display skips."
  [row]
  (def ms (or (transcript/iso-ms (row :timestamp)) 0))
  (case (row :type)
    "message" (row :message)
    "custom_message" (let [fields (table ;(kvs row))]
                        (each k envelope-keys (put fields k nil))
                        (table/to-struct (merge-into fields {:role "custom" :timestamp (row :timestamp)})))
    "compaction"
    (let [m @{:role "compactionSummary" :summary (get row :summary "") :tokensBefore (get row :tokensBefore 0)
              :customInstructions (row :customInstructions) :harnessDigest (row :harnessDigest)
              :timestamp ms}]
      (when (row :harnessDigest) (put m :harnessStateFingerprint (row :harnessStateFingerprint)))
      (table/to-struct m))
    "branch_summary" {:role "branchSummary" :summary (get row :summary "") :fromId (row :fromId) :timestamp ms}
    nil))

(defn rows
  "The display rows of the branch to `leaf` (default the transcript's leaf)."
  [transcript-rows &opt leaf]
  (keep |(when-let [m (row-message $)] {:entryId ($ :id) :message m})
        (transcript/branch transcript-rows leaf)))

(defn continues-run?
  "Whether a display message continues the run before it: a page never starts at one."
  [message]
  (truthy? (index-of (get message :role) ["toolResult" "custom"])))

(defn settle-cut
  ```Move a page boundary `cut` (an index into the display rows `drows`)
  earlier until the page below it starts at neither a tool result nor a
  custom row, and no tool call is split from its result.```
  [drows cut]
  (var cut cut)
  (while (and (pos? cut) (< cut (length drows)) (continues-run? ((drows cut) :message)))
    (-- cut))
  # Pair calls with results as replay does (a result takes the newest pending
  # call of its id), then move only across the pairs the cut separates,
  # newest result first.
  (def pending @{})
  (def pairs @[])
  (eachp [i r] drows
    (def m (r :message))
    (case (get m :role)
      "assistant" (when (indexed? (m :content))
                    (each b (m :content)
                      (when (and (= (get b :type) "toolCall") (string? (get b :id)))
                        (if-let [calls (pending (b :id))] (array/push calls i) (put pending (b :id) @[i])))))
      "toolResult" (when-let [calls (pending (m :toolCallId))
                              call (array/pop calls)]
                     (array/push pairs [call i]))
      nil))
  (each [call result] (reverse pairs)
    (when (and (< call cut) (>= result cut)) (set cut call)))
  cut)

(defn page
  ```A page of display rows ending before the row whose entry id is
  `before` (default: the newest rows), at most `limit` rows (default 50),
  cut where a page may start. Returns {:rows :has-more}.```
  [drows &named before limit]
  (def end (if before (or (find-index |(= ($ :entryId) before) drows) (length drows)) (length drows)))
  (def start (settle-cut drows (max 0 (- end (or limit 50)))))
  {:rows (array/slice drows start end) :has-more (pos? start)})

# ------------------------------------------------------------------
# Image payloads

(def- b64-alphabet "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")

(defn elide-image-payloads
  ```The attach snapshot's image elision: a tool result's image block travels
  with its data replaced by "" plus :elidedBytes (and :widthPx/:heightPx
  when it is a PNG whose header names them); the store keeps the payload.```
  [messages]
  (defn elide [b]
    (def data (get b :data))
    (if (and (= (get b :type) "image") (string? data) (not (empty? data)) (string? (get b :mimeType)))
      (do
        # A PNG's size is in its IHDR chunk: bytes 16-23, within the first
        # 32 base64 digits.
        (def digits (map |(string/find (string/from-bytes $) b64-alphabet) (string/slice data 0 (min 32 (length data)))))
        (def bytes @[])
        (when (and (= (b :mimeType) "image/png") (= 32 (length digits)) (all number? digits))
          (loop [i :range [0 32 4]]
            (def n (+ (* 262144 (digits i)) (* 4096 (digits (+ i 1))) (* 64 (digits (+ i 2))) (digits (+ i 3))))
            (array/push bytes (band 0xFF (brshift n 16)) (band 0xFF (brshift n 8)) (band 0xFF n))))
        (def be32 |(+ (* 16777216 (bytes $)) (* 65536 (bytes (+ $ 1))) (* 256 (bytes (+ $ 2))) (bytes (+ $ 3))))
        (table/to-struct
          (merge b {:data "" :elidedBytes (length data)}
                 (if (and (= 24 (length bytes)) (= "IHDR" (string/from-bytes ;(slice bytes 12 16))))
                   {:widthPx (be32 16) :heightPx (be32 20)}
                   {}))))
      b))
  (map |(if (and (= (get $ :role) "toolResult") (indexed? (get $ :content)))
          (struct ;(kvs $) :content (tuple/slice (map elide ($ :content))))
          $)
       messages))
