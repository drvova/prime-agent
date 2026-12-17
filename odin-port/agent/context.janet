# Append-only history of normalized messages with exact recall by entry id.
# Visibility is separate: the model sees a projection that keeps every visible
# tool call paired with a result, replacing hidden results with a recall stub.

(defn new-context []
  @{:history @[] :hidden @{}})

(defn record-entry [ctx message &opt meta]
  (contract-decode (get message-contracts (message :role)) message)
  (def history (ctx :history))
  (def id (length history))
  (array/push history {:id id :message message :meta meta})
  id)

(defn recall-entry [ctx id]
  (assert (and (int? id) (<= 0 id) (< id (length (ctx :history)))) "invalid history id")
  (get (ctx :history) id))

(defn evict-entry [ctx id]
  (recall-entry ctx id)
  (put (ctx :hidden) id true)
  id)

(defn restore-entry [ctx id]
  (recall-entry ctx id)
  (put (ctx :hidden) id nil)
  id)

(defn visible-entries [ctx]
  (filter |(not (get (ctx :hidden) ($ :id))) (ctx :history)))

(defn- call-ids [entry]
  (seq [b :in (get-in entry [:message :content]) :when (= :tool-call (b :type))] (b :id)))

(defn- stub [call entry-id]
  {:role :tool-result :id (call :id) :name (call :name) :error true
   :content [{:type :text :text (string "[result hidden; recall history entry " entry-id "]")}]})

(defn visible-messages [ctx]
  (def visible-calls @{})
  (each entry (visible-entries ctx) (each id (call-ids entry) (put visible-calls id true)))
  (def result-entries @{})
  (each entry (ctx :history)
    (when (= :tool-result (get-in entry [:message :role]))
      (put result-entries (get-in entry [:message :id]) entry)))
  (def out @[])
  (each entry (visible-entries ctx)
    (def message (entry :message))
    (if (= :tool-result (message :role))
      (when (visible-calls (message :id)) (array/push out message))
      (do
        (array/push out message)
        (each b (message :content)
          (when (= :tool-call (b :type))
            (def result (result-entries (b :id)))
            (when (and result (get (ctx :hidden) (result :id)))
              (array/push out (stub b (result :id)))))))))
  out)
