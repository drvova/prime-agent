# Browsing and editing the queued messages (pa-tui `queued.rs`
# `QueueSelection`, `session_ui/queue.rs`): Alt+Up selects the newest
# queued message (steers first, then follow-ups, each oldest first, so the
# browse walks back from the last follow-up) and shows it in the editor, the
# draft set aside; Alt+Down walks newer, and past the newest the draft comes
# back. Ctrl+Alt+Up/Down swap the selected message with its neighbour in its
# lane. While one is selected, Enter replaces it with the editor's text as a
# steer, Alt+Enter as a follow-up, and an empty editor deletes it; each edit is
# the daemon's `session.mutate_queued_message`, addressed by the lane, the
# index and the text this window saw there (another row there rejects it).
# A queue update that moves or changes the selected message ends the browse.

(import ./keybindings :as kb)
(import ./editor :as editor)
(import ./screens :as screens)

(kb/define "app.message.navigateOlder" ["alt+up"] "Select older pending message")
(kb/define "app.message.navigateNewer" ["alt+down"] "Select newer pending message or draft")
(kb/define "app.message.moveEarlier" ["ctrl+alt+up"] "Move selected pending message earlier")
(kb/define "app.message.moveLater" ["ctrl+alt+down"] "Move selected pending message later")

(def- lane-names {"steering" "Steering" "followUp" "Follow-up"})

(defn items
  "The queue view `queue` as the browse walks it: [{:list :index :position :text}], steers first."
  [queue]
  (seq [list :in ["steering" "followUp"]
        [i text] :pairs (get queue (keyword list) [])]
    {:list list :index i :position i :text text}))

(defn selected "The queued message the browse has selected, or nil." [app]
  (when-let [b (app :queue-browse)] (get (b :items) (b :cursor))))

(defn- finish
  # End the browse: the draft set aside goes back into the editor.
  [app]
  (def b (app :queue-browse))
  (put app :queue-browse nil)
  (editor/set-text (app :editor) (b :draft)))

(defn browse
  ```Move the selection one message older (`dir` -1) or newer (1); the
  editor shows the selected message.```
  [app dir]
  (def ed (app :editor))
  (if-let [b (app :queue-browse)]
    (let [next (+ (b :cursor) dir)]
      (cond
        (neg? next) nil
        (>= next (length (b :items))) (finish app)
        (do (put b :cursor next) (editor/set-text ed ((get (b :items) next) :text)))))
    (when (neg? dir)
      (def all (items (app :queue)))
      (unless (empty? all)
        (put app :queue-browse @{:items all :cursor (dec (length all)) :draft (editor/text ed)})
        (screens/count-use app :tui_queue_edit_count)
        (editor/set-text ed ((last all) :text))))))

(defn- mutate
  # Send `edit` for `item`; `on-applied` runs when it applied, else the
  # chat says why and the editor gets `restore` back (an edit's text).
  [app item edit on-applied &opt restore]
  (screens/call app "session.mutate_queued_message"
                {:list (item :list) :index (item :index) :expected (item :text) :edit edit}
                (fn [app ok r]
                  (if (and ok (= (r :status) "applied"))
                    (on-applied app)
                    (do (when restore (editor/set-text (app :editor) restore))
                      (screens/notice app (cond (not ok) (string "error: " r)
                                                (= (edit :action) "move") "Queue changed; reorder not applied"
                                                "Queue changed; edit kept in the editor")
                                      :warning))))))

(defn move
  "Swap the selected message with its neighbour in its lane, earlier (`dir` -1) or later (1)."
  [app dir]
  (when-let [item (selected app)
             b (app :queue-browse)
             other (get (b :items) (+ (b :cursor) dir))
             _ (= (other :list) (item :list))]
    (mutate app item {:action "move" :direction dir}
            (fn [app]
              # Mirrored here at once; the queue update that follows agrees.
              (when-let [b (app :queue-browse) q (get-in app [:queue (keyword (item :list))])]
                (def q (array/slice q))
                (put q (item :index) (other :text))
                (put q (other :index) (item :text))
                (put app :queue (merge (app :queue) {(keyword (item :list)) q}))
                (put b :items (items (app :queue)))
                (put b :cursor (+ (b :cursor) dir)))))))

(defn apply-edit
  ```A submit while a message is selected: `text` replaces it, moved to
  lane `list` ("steering" for Enter, "followUp" for the follow-up key); an
  empty text deletes it. A rejected edit leaves the text in the editor.```
  [app text list]
  (def item (selected app))
  (def trimmed (string/trim text))
  (editor/clear (app :editor))
  (mutate app item (if (empty? trimmed) {:action "delete"} {:action "replace" :text trimmed :list list})
          (fn [app]
            (unless (empty? trimmed) (editor/history-add (app :editor) trimmed))
            (when (app :queue-browse) (finish app)))
          text))

(defn refresh
  ```The queue changed (a `queue_update`): the browse keeps its selection
  only when the message it addresses is still there, unchanged.```
  [app]
  (when-let [b (app :queue-browse)
             item (selected app)]
    (def all (items (app :queue)))
    (if-let [i (find-index |(and (= ($ :list) (item :list)) (= ($ :index) (item :index))) all)
             _ (= ((all i) :text) (item :text))]
      (do (put b :items all) (put b :cursor i))
      (finish app))))

(defn header
  "The strip's header while a message is selected: its lane and position, and the keys."
  [app]
  (when-let [item (selected app)]
    (def km (app :keymap))
    (defn k [id] (or (kb/hint km id) "unbound"))
    (string (lane-names (item :list)) " " (inc (item :position)) " · "
            (k "app.message.navigateOlder") "/" (k "app.message.navigateNewer") " browse · "
            (k "app.message.moveEarlier") "/" (k "app.message.moveLater") " reorder · enter steers · "
            (k "app.message.followUp") " queues · empty deletes")))

(put screens/actions "app.message.navigateOlder" (fn [app] (browse app -1) true))
(put screens/actions "app.message.navigateNewer" (fn [app] (browse app 1) true))
(put screens/actions "app.message.moveEarlier" (fn [app] (move app -1) true))
(put screens/actions "app.message.moveLater" (fn [app] (move app 1) true))
