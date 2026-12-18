# The session todo list, a hosted operation (Rust: pa-core interaction/todo.rs and the
# kernel's `todo`). It lives in the agent's context and is persisted with it, so it
# survives a reload. Requests and replies are JSON: {items: [{id text status note? phase?}]}.
#   set:    {items: [text | {text id? status? note? phase?} | {phase items: [...]}]} replaces
#           the list (empty clears it); a missing id is the next free number, a missing
#           status "pending"; one item is in progress at a time (the first keeps it).
#   update: {changes: [{id | task, status?, text?, note?}]} patches the items named by id
#           or exact text, all or none; note "" clears a note. Starting an item sets any
#           other active one back to pending.

(def- max-items 100)
(def- max-text-chars 500)
(def- quoted-open-tasks 5)
(def- statuses ["pending" "in_progress" "done" "dropped"])

(defn- field [value key] (when (dictionary? value) (get value key)))

(defn- checked-text [text name]
  (def text (string/trim text))
  (when (empty? text) (errorf "todo %s must not be empty" name))
  # Characters, not bytes: count UTF-8 lead bytes.
  (when (> (count |(not= 0x80 (band $ 0xC0)) text) max-text-chars)
    (errorf "todo %s is longer than %d characters" name max-text-chars))
  text)

(defn- parse-status [value]
  (unless (and (string? value) (index-of value statuses))
    (error "todo status must be one of pending, in_progress, done, dropped"))
  value)

(defn- parse-note [value]
  (unless (string? value) (error "todo note must be a string"))
  (unless (empty? (string/trim value)) (checked-text value "note")))

(defn- parse-list [data]
  (def entries (field data :items))
  (unless (indexed? entries) (error "todo.set requires an items list"))
  # A phase entry ({phase items}) stands for its items, each in that phase.
  (def items @[])
  (each entry entries
    (def group (field entry :items))
    (cond
      (nil? group) (array/push items [entry nil])
      (indexed? group)
      (let [phase (field entry :phase)]
        (unless (string? phase) (error "a todo phase needs a 'phase name beside its 'items"))
        (def phase (checked-text phase "phase"))
        (each item group (array/push items [item phase])))
      (error "a todo phase's 'items is a list of items")))
  (when (> (length items) max-items) (errorf "a todo list holds at most %d items" max-items))
  (def seen @{})
  (each [item _] items
    (when-let [id (field item :id)]
      (when (string? id)
        (when (seen id) (errorf "duplicate todo id %j" id))
        (put seen id true))))
  (var next-id 1)
  (def parsed
    (seq [[item group-phase] :in items]
      (def id
        (case (type (field item :id))
          :nil (do (var candidate (string next-id))
                 (while (seen candidate) (++ next-id) (set candidate (string next-id)))
                 (++ next-id)
                 (put seen candidate true)
                 candidate)
          :string (if (empty? (string/trim (field item :id))) (error "a todo id must be a non-empty string") (field item :id))
          (error "a todo id must be a non-empty string")))
      (def text (if (string? item) item (field item :text)))
      (unless (string? text) (errorf "todo %j needs text" id))
      (def phase (or group-phase
                     (when-let [p (field item :phase)]
                       (unless (string? p) (error "todo phase must be a string"))
                       (checked-text p "phase"))))
      @{:id id :text (checked-text text "text")
        :status (if (nil? (field item :status)) "pending" (parse-status (field item :status)))
        :note (when-let [n (field item :note)] (parse-note n))
        :phase phase}))
  (var active false)
  (each item parsed
    (when (= "in_progress" (item :status))
      (if active (put item :status "pending") (set active true))))
  {:items (map table/to-struct parsed)})

(defn- open-items [list] (filter |(index-of ($ :status) ["pending" "in_progress"]) (list :items)))

# The error for a change whose item is not on the list, quoting the open tasks.
(defn- missing [list what]
  (def open (open-items list))
  (cond
    (empty? (list :items)) (errorf "%s; the list is empty (set one first)" what)
    (empty? open) (errorf "%s; the list has no open tasks" what)
    (let [quoted (string/join (map |(string/format "%s %j" ($ :id) ($ :text)) (take quoted-open-tasks open)) ", ")
          more (- (length open) quoted-open-tasks)]
      (errorf "%s; open tasks: %s%s; nothing was changed" what quoted
              (if (pos? more) (string " (+" more " more)") "")))))

(defn- patched [current data]
  (def changes (field data :changes))
  (unless (and (indexed? changes) (not (empty? changes)))
    (error "todo.update requires a non-empty changes list"))
  (def items (map |(table ;(kvs $)) (current :items)))
  (each change changes
    (def id (field change :id))
    (def task (field change :task))
    (def at
      (cond
        (and (string? id) (string? task)) (error "a todo change names its item by 'id or by 'task, not both")
        (string? id) (or (find-index |(= id ($ :id)) items) (missing current (string/format "no todo with id %j" id)))
        (string? task)
        (let [matching (seq [[i item] :pairs items :when (= (item :text) (string/trim task))] i)]
          (when (empty? matching) (missing current (string/format "no todo %j" task)))
          (when (> (length matching) 1) (errorf "more than one todo reads %j; name it by 'id" task))
          (first matching))
        (error "a todo change names the item it changes by 'id or 'task")))
    (when-let [value (field change :status)]
      (def status (parse-status value))
      (when (= "in_progress" status)
        (each item items (when (= "in_progress" (item :status)) (put item :status "pending"))))
      (put (items at) :status status))
    (when-let [text (field change :text)]
      (unless (string? text) (error "todo text must be a string"))
      (put (items at) :text (checked-text text "text")))
    (when-let [note (field change :note)]
      (put (items at) :note (parse-note note))))
  {:items (map table/to-struct items)})

# The hosted operation: (op json) -> the whole list as JSON. A change is persisted
# before it takes effect; a failed write leaves the previous list in force.
(defn todo-handler [ctx]
  (fn [[op data] _]
    (json-encode
      (case op
        "get" (ctx :todos)
        "set" (set-todos ctx (parse-list (json-decode data)))
        "update" (set-todos ctx (patched (ctx :todos) (json-decode data)))
        (error "unknown todo request")))))
