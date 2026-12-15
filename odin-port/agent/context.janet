# History is append-only through this interface; visibility is separate.
(defn new-context []
  @{:history @[] :hidden @{}})

(defn record-entry [ctx role content]
  (assert (keyword? role))
  (assert (string? content))
  (def history (ctx :history))
  (def entry [(length history) role content])
  (array/push history entry)
  (entry 0))

(defn recall-entry [ctx id]
  (assert (and (integer? id) (<= 0 id) (< id (length (ctx :history)))) "invalid history id")
  (get (ctx :history) id))

(defn evict-entry [ctx id]
  (recall-entry ctx id)
  (put (ctx :hidden) id true)
  id)

(defn restore-entry [ctx id]
  (recall-entry ctx id)
  (put (ctx :hidden) id nil)
  id)

(defn visible-history [ctx]
  (def out @[])
  (each entry (ctx :history)
    (unless (get (ctx :hidden) (entry 0))
      (array/push out entry)))
  out)
