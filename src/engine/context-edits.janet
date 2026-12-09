# Context edits: the model drops `eval` results that turned out to be dead
# ends from its own request view, restores them, and notes corrections on
# them (pa-core session_engine/context_edits).
#
# Only the view changes: the conversation keeps every result whole. Each
# result the model re-reads ends with `[result <handle>]`; a dropped one
# stands as a one-line stub naming how to bring it back, and a note follows
# the result it corrects. A handle is eight hex digits of the result's call
# id (FNV-1a); a full call id works too.

(use ../dsl)

(def note-max "The longest note a result may carry, in characters." 500)
(def custom-type "The custom transcript entry each edit is saved as (never in the model's context)." "context_edit")
(def- preview-chars 80)

(defn handle
  "A result's handle: eight hex digits of its call id's 32-bit FNV-1a hash."
  [id]
  (var h 2166136261)
  (each b id
    (set h (+ (- h (% h 256)) (bxor (% h 256) b)))
    # h * 16777619 mod 2^32, kept inside a double's exact range.
    (set h (% (+ (* h 403) (* (% h 256) 16777216)) 4294967296)))
  (string/format "%08x" h))

(defn make-edits
  "A session's edits: on unless `enabled` is false."
  [&opt enabled]
  @{:enabled (not= enabled false) :dropped @{} :notes @{}})

(defn- result-ids [messages]
  (seq [m :in messages :when (= (m :role) :tool)] (m :id)))

(defn- resolve-handle [ids wanted]
  (def w (string/trim wanted))
  (if (index-of w ids)
    w
    (let [hits (filter |(= (handle $) w) ids)]
      (case (length hits)
        1 (first hits)
        0 (errorf "context-edit: no result in the context has the handle %s" w)
        (errorf "context-edit: two results share the handle %s; name one by its call id" w)))))

(defn status
  "{:enabled :dropped [handles] :notes {handle note}} for the results `messages` hold."
  [edits messages]
  (def ids (result-ids messages))
  {:enabled (edits :enabled)
   :dropped (seq [id :in ids :when (get-in edits [:dropped id])] (handle id))
   :notes (table/to-struct (tabseq [id :in ids :when (get-in edits [:notes id])]
                             (handle id) (get-in edits [:notes id])))})

(defn apply-edit
  ```Apply one `context-edit` call ({:drop :restore :note :at}) against the
  results `messages` hold; returns {:edit e :status s}. Raises naming the
  problem (edits off, an unknown handle, a note without a target).```
  [edits messages p]
  (unless (edits :enabled)
    (error "context-edit is off: the user set \"contextEdits\": {\"enabled\": false} in the settings"))
  (def ids (result-ids messages))
  (defn handles [x] (cond (nil? x) [] (string? x) [x] x))
  (def drop (map |(resolve-handle ids $) (handles (p :drop))))
  (def restore (map |(resolve-handle ids $) (handles (p :restore))))
  (def notes @{})
  (when-let [note (p :note)]
    (when (> (length note) note-max)
      (errorf "context-edit: a note holds at most %d characters" note-max))
    (def targets (cond (p :at) [(resolve-handle ids (p :at))]
                       (not (empty? drop)) drop
                       (error "context-edit: :note needs :at, or results to :drop")))
    (each t targets (put notes t (string/trim note))))
  (when (and (empty? drop) (empty? restore) (empty? notes))
    (error "context-edit: name results to :drop or :restore, or a :note"))
  (each id drop (put (edits :dropped) id true))
  (each id restore (put (edits :dropped) id nil))
  (eachp [id n] notes (put (edits :notes) id (if (empty? n) nil n)))
  {:edit {:drop drop :restore restore :notes (table/to-struct notes)}
   :status (status edits messages)})

(defn adopt
  ```Apply one saved edit ({:drop :restore :notes}, as a transcript's
  custom entry holds it, an empty note clearing one) to `edits`.```
  [edits data]
  (each id (get data :drop []) (put (edits :dropped) id true))
  (each id (get data :restore []) (put (edits :dropped) id nil))
  (eachp [id n] (get data :notes {})
    (put (edits :notes) (string id) (if (empty? n) nil n))))

(defn view
  ```The messages as the model's request sees them: each `eval` result ends with
  its handle (and its note); a dropped one is a one-line stub.```
  [edits messages]
  (if-not (edits :enabled)
    messages
    (map (fn [m]
           (if (not= (m :role) :tool)
             m
             (let [id (m :id) h (handle id) note (get-in edits [:notes id])]
               (if (get-in edits [:dropped id])
                 (let [first-line (or (find |(not (empty? (string/trim $))) (string/split "\n" (get m :text ""))) "")]
                   (merge m {:text (string "[dropped " h ": " (string/slice first-line 0 (min preview-chars (length first-line)))
                                           (if note (string "; note: " note) "")
                                           "] ((context-edit :restore [\"" h "\"]) brings it back)")}))
                 (merge m {:text (string (get m :text "") (if note (string "\n[note] " note) "") "\n[result " h "]")})))))
         messages)))

(def-tool context-edit
  ```Edit your own view of the conversation (the transcript keeps every
  result): :drop a result handle (or a list) to replace those results with a
  one-line stub, :restore handles to bring them back, :note text :at handle to
  leave a correction after a result (with :drop and no :at, on each dropped
  stub; "" clears it). Every result ends with [result <handle>]. Returns
  {:enabled :dropped :notes}; :status true edits nothing and returns the same.```
  {:effect :state}
  [&named drop [:maybe :any] restore [:maybe :any] note [:maybe :string] at [:maybe :string]
   status [:maybe :boolean]]
  ((ctx :host-call) "context.edit" {:drop drop :restore restore :note note :at at :status status}))

(defn serve
  "Answer the kernel's \"context.edit\" call against session `s`'s conversation."
  [s p]
  (if (p :status)
    (status (s :context-edits) (s :messages))
    (let [r (apply-edit (s :context-edits) (s :messages) p)
          e (r :edit)]
      ((s :on-event) {:type :context-edit :edit e})
      # Saved as a custom entry, so a reopened or revived session renders the same view.
      (array/push (s :custom-entries)
                  {:customType custom-type
                   :data (table/to-struct @{:drop (unless (empty? (e :drop)) (e :drop))
                                            :restore (unless (empty? (e :restore)) (e :restore))
                                            :notes (unless (empty? (e :notes)) (e :notes))})})
      (r :status))))
