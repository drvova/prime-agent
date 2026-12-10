# The session todo list and its reminders.
#
# A list is an array of items {:id :text :status :note :phase}, :status one
# of "pending", "in_progress", "done" and "dropped" (given up). One item is
# in progress at a time. The kernel's `todo` sets or patches it in the
# kernel; every cell's reply carries the list, so the host keeps a copy the
# reminders read (pa-core interaction/todo and session_engine/todo_reminder).
#
# Reminders: a run (a turn) that has run several cells without a list is
# told to set one (after 4 cells; 1 with todoEager "always"), and a list with
# open items that has not changed for 6 cells in a row is told to be
# updated; each once until the list changes. A turn that ends with open
# items is reminded of them and goes on, at most todoRemindersMax times per
# prompt (3), unless its reply asks the user something, no cell ran since
# the last reminder, or a spending cap is spent.

(use ../dsl)

(def max-items "The most items one list holds: a plan, not a backlog." 100)
(def max-text "The longest item text, note or phase name, in characters." 500)
(def- quoted-open 5)
(def no-list-cells "Cells in a run without a list before it is told to set one." 4)
(def stale-cells "Cells in a row without a change to a list with open items before it is told." 6)
(def default-turn-end-max "Turn-end reminders per prompt (todoRemindersMax)." 3)

(def statuses ["pending" "in_progress" "done" "dropped"])

(defn open? "Whether an item is still to do." [item]
  (truthy? (index-of (item :status) ["pending" "in_progress"])))

(defn open-items "A list's open items." [list] (filter open? list))

(defn- checked-text [text field]
  (unless (string? text) (errorf "todo %s must be a string" field))
  (def t (string/trim text))
  (when (empty? t) (errorf "todo %s must not be empty" field))
  (when (> (length t) max-text) (errorf "todo %s is longer than %d characters" field max-text))
  t)

(defn- checked-status [s]
  (def s (if (keyword? s) (string s) s))
  (unless (index-of s statuses)
    (error "todo status must be one of pending, in_progress, done, dropped"))
  s)

(defn- checked-note [n]
  (unless (string? n) (error "todo note must be a string"))
  (unless (empty? (string/trim n)) (checked-text n "note")))

(defn parse-list
  ```A new list from `entries`: each a text, an item {:text :id :status :note
  :phase}, or a phase {:phase name :items [...]} standing for its items. A
  missing id becomes the next free number, a missing status "pending"; the
  first in-progress item keeps that status.```
  [entries]
  (def flat @[])
  (each e entries
    (if (and (dictionary? e) (e :items))
      (do (unless (indexed? (e :items)) (error "a todo phase's :items is a list of items"))
        (unless (string? (e :phase)) (error "a todo phase needs a :phase name beside its :items"))
        (def phase (checked-text (e :phase) "phase"))
        (each i (e :items) (array/push flat [i phase])))
      (array/push flat [e nil])))
  (when (> (length flat) max-items) (errorf "a todo list holds at most %d items" max-items))
  (def seen @{})
  (each [i _] flat
    (when-let [id (and (dictionary? i) (i :id))]
      (when (seen id) (errorf "duplicate todo id %j" id))
      (put seen id true)))
  (var next-id 1)
  (var active false)
  (map (fn [[i group-phase]]
         (def id (if (and (dictionary? i) (i :id))
                   (if (and (string? (i :id)) (not (empty? (string/trim (i :id))))) (i :id)
                     (error "a todo id must be a non-empty string"))
                   (do (while (seen (string next-id)) (++ next-id))
                     (put seen (string next-id) true)
                     (string next-id))))
         (def text (if (string? i) i (or (get i :text) (errorf "todo %j needs text" id))))
         (def phase (or group-phase (when (and (dictionary? i) (i :phase)) (checked-text (i :phase) "phase"))))
         (var status (if (and (dictionary? i) (i :status)) (checked-status (i :status)) "pending"))
         (when (= status "in_progress")
           (if active (set status "pending") (set active true)))
         (def note (when (and (dictionary? i) (i :note)) (checked-note (i :note))))
         (table/to-struct @{:id id :text (checked-text text "text") :status status :note note :phase phase}))
       flat))

(defn- missing [list what]
  (def open (open-items list))
  (cond
    (empty? list) (errorf "%s; the list is empty (set one first)" what)
    (empty? open) (errorf "%s; the list has no open tasks" what)
    (errorf "%s; open tasks: %s%s; nothing was changed" what
            (string/join (map |(string ($ :id) " " (string/format "%j" ($ :text))) (take quoted-open open)) ", ")
            (if (> (length open) quoted-open) (string " (+" (- (length open) quoted-open) " more)") ""))))

(defn patch
  ```Apply every change to `list`, or none: each change {:id or :task, :status
  :text :note} names its item by id or exact text; a note "" clears it.
  Starting an item sets any other in-progress one back to pending.```
  [list changes]
  (when (empty? changes) (error "a todo merge needs at least one change"))
  (def out (map |(table ;(kvs $)) list))
  (each c changes
    (def at
      (cond
        (and (c :id) (c :task)) (error "a todo change names its item by :id or by :task, not both")
        (c :id) (or (find-index |(= ($ :id) (c :id)) out) (missing list (string/format "no todo with id %j" (c :id))))
        (c :task) (let [hits (filter |(= (($ 1) :text) (string/trim (c :task))) (pairs out))]
                    (when (empty? hits) (missing list (string/format "no todo %j" (c :task))))
                    (when (> (length hits) 1) (errorf "more than one todo reads %j; name it by :id" (c :task)))
                    ((first hits) 0))
        (error "a todo change names the item it changes by :id or :task")))
    (when-let [s (c :status)]
      (def s (checked-status s))
      (when (= s "in_progress")
        (each item out (when (= (item :status) "in_progress") (put item :status "pending"))))
      (put (out at) :status s))
    (when-let [t (c :text)] (put (out at) :text (checked-text t "text")))
    (when-let [n (c :note)] (put (out at) :note (checked-note n))))
  (map table/to-struct out))

(def-tool todo
  ```The session todo list, shown to the user. Without arguments, the list.
  :set replaces it (an empty list clears it): each item a text, an item
  {:text :id :status :note :phase}, or a phase {:phase "Fix" :items [...]}.
  :merge patches it: each change {:id or :task, :status :text :note}, all or
  none. :status is "pending", "in_progress", "done" or "dropped"; one item is
  in progress at a time. Mark each item done or dropped before you finish.```
  {:effect :state}
  [&named set [:maybe [:array :any]] merge [:maybe :any]]
  (def K (ctx :kernel))
  (when set (put K :todo (parse-list set)))
  (when merge (put K :todo (patch (get K :todo []) (if (dictionary? merge) [merge] merge))))
  # The user sees the list as it is set, not when the cell ends.
  (when-let [f (and (or set merge) (ctx :todo-changed))] (f (get K :todo [])))
  (get K :todo []))

# ------------------------------------------------------------------
# Reminders

(def no-list-text
  "[todo-reminder]\n\nThis task has run several cells without a todo list. If it has 3 or more steps, set the list in your next cell, together with the work.")

(def stale-text
  "[todo-reminder]\n\nYour todo list has open items and has not changed for several cells. Update it in your next cell, together with the work (`:merge`).")

(defn make-reminder
  ```A session's reminder state. :watched (a root session a user watches; an
  unwatched one is told only at a turn's end), :eager ("always" or
  "default"), :turn-end-max (0 turns the turn-end reminder off).```
  [&named watched eager turn-end-max]
  @{:watched (truthy? watched) :eager (or eager "default")
    :turn-end-max (if (nil? turn-end-max) default-turn-end-max turn-end-max)
    :list @[] :run-cells 0 :stale 0 :changed false :told false :told-turn-end 0 :awaiting-progress false})

(defn run-started
  "A run (a prompt's turn) starts over `list`."
  [r list]
  (merge-into r {:list list :run-cells 0 :stale 0 :changed false :told false
                 :told-turn-end 0 :awaiting-progress false}))

(defn cell-finished
  ```Count an eval cell that left `list`: the reminder's text when the run now
  owes one, else nil.```
  [r list]
  (put r :awaiting-progress false)
  (when (r :watched)
    (update r :run-cells inc)
    (if (deep= list (r :list))
      (update r :stale inc)
      (merge-into r {:list list :stale 0 :changed true :told false}))
    (def owed
      (if (empty? (open-items list))
        (when (and (>= (r :run-cells) (if (= (r :eager) "always") 1 no-list-cells)) (not (r :changed)))
          no-list-text)
        (when (>= (r :stale) stale-cells) stale-text)))
    (when (and owed (not (r :told)))
      (put r :told true)
      owed)))

(defn- plain [line]
  (string/ascii-lower (string/trim (string/triml (string/trim line) "-*>#  ") "*_` ")))

(defn- question? [line] (let [p (plain line)] (or (string/has-suffix? "?" p) (string/has-suffix? "\xef\xbc\x9f" p))))

(defn- cue? [line]
  (def p (plain line))
  (def p (if (string/has-prefix? "please " p) (string/slice p 7) p))
  (or (some (fn [w] (and (string/has-prefix? w p)
                         (let [c (get p (length w))] (not (and c (or (<= 48 c 57) (<= 97 c 122)))))))
            ["confirm" "reply" "choose" "pick" "decide" "advise" "answer" "approve"])
      (some |(string/find $ p) ["let me know" "if you confirm" "your call" "awaiting your"])))

(defn asks-the-user?
  ```Whether a reply's closing text asks the user something: its last line or
  last sentence is a question, it closes with a request for a reply, or a
  one-line recommendation follows a question.```
  [text]
  (def paragraphs (filter |(not (empty? $)) (map string/trim (string/split "\n\n" (string/trim text)))))
  (when-let [closing (last paragraphs)]
    (def last-line (last (string/split "\n" closing)))
    (def sentences (filter |(not (empty? (string/trim $))) (peg/match ~(any (+ (capture (some (if-not (set ".!") 1))) (set ".!"))) closing)))
    (def last-sentence (or (last sentences) ""))
    (truthy?
      (or (question? last-line) (question? last-sentence) (cue? last-line)
          (when (and (>= (length paragraphs) 2) (= 1 (length (string/split "\n" closing))))
            (def previous-last (last (string/split "\n" (paragraphs (- (length paragraphs) 2)))))
            (or (cue? previous-last) (and (question? previous-last) (some |(string/has-prefix? $ (plain closing))
                                                          ["i recommend" "i'd recommend" "i would recommend"
                                                           "my recommendation" "recommendation:" "recommended:"]))))))))

(defn turn-ended
  ```The reminder that continues a turn which answered with open items, or nil
  when the turn's end is left alone. `reply` is the final text; :budget-spent
  when a spending cap or goal budget is spent.```
  [r list reply &named budget-spent]
  (def max (r :turn-end-max))
  (def open (open-items list))
  (cond
    (zero? max) nil
    (empty? open) (do (put r :told-turn-end 0) (put r :awaiting-progress false) nil)
    (or (>= (r :told-turn-end) max) (r :awaiting-progress) budget-spent (asks-the-user? reply)) nil
    (do
      (update r :told-turn-end inc)
      (put r :awaiting-progress true)
      (def lines @[])
      (var current-phase nil)
      (each item open
        (when (and (item :phase) (not= (item :phase) current-phase))
          (set current-phase (item :phase))
          (array/push lines current-phase))
        (array/push lines (string (if (item :phase) "  " "") "- " (item :id) " " (item :text))))
      (string "[todo-reminder]\n\nYou stopped with " (length open) " open todo item" (if (= 1 (length open)) "" "s") ":\n"
              (string/join lines "\n")
              "\n\nContinue with them, or mark each done (or dropped, when it is no longer needed) with :merge. "
              (if (r :watched) "If you need the user, ask them." "If something blocks them, say what in your reply.")
              " (Reminder " (r :told-turn-end) "/" max ")"))))
