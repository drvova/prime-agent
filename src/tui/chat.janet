# The chat view (pa-tui `chat.rs`, `tool_card/`, `view/`): the session's
# rows built from its stream's wire events and from an attach snapshot's
# messages, rendered at a width, and the window onto them that scrolls back.
#
# An entry is a table with :kind
#   :splash     {:cwd :model}              the brand header a chat starts with
#   :user       {:text}                    a prompt
#   :assistant  {:text :streaming}         a reply's text, markdown
#   :call       {:id :code :result :open}  an eval cell and its result (its
#                                          images, src/tui/images.janet; the
#                                          :diffs, :bash-commands and the
#                                          printed value (:returned) the changes
#                                          panel folds and the card draws;
#                                          :open when a click expanded it,
#                                          :diffs-toggled when a click on its
#                                          diffs flipped them from the view's
#                                          level)
#   :notice     {:text :role}              a status row (turn end, retry, crash...)
#   :run-summary {:text :cache-hit}        how long a run worked and what it cost
#                                          (src/tui/loader.janet)
#   :bash       {:command :excluded :running :output :exit-code :cancelled
#                :truncated}               a user's `!` command (bash_card)
# Each entry keeps its rendered lines per width and version, so a frame only
# renders what changed (a streaming reply).

(import ./width :as width)
(import ./markdown :as markdown)
(import ./highlight :as highlight)
(import ./bash_card :as bash-card)
(import ./notices :as notices)
(import ./images :as images)
(import ./cell_diffs :as cell-diffs)

(def collapsed-result-lines "A cell result's rows shown while the view is collapsed." 12)

(defn bash-outline
  ```The `bash` calls of a cell's `code` when they make up most of it (pa-tui
  `code_preview/scheme.rs` `dominant_bash`): {:first (the first call's
  literal command, "" when it is not a literal) :count (the calls) :lines
  (the lines of the top-level forms that call it) :cell-lines (the code's
  non-empty lines)}, when the lines are at least half the cell's; nil
  otherwise, and for code that does not parse.```
  [code]
  (def cell-lines (count |(not (empty? (string/trim $))) (string/split "\n" code)))
  # Each top-level form with the lines it starts and ends on, read a byte at
  # a time so a form's end is where the reader finished it.
  (def p (parser/new))
  (def [ok forms]
    (protect
      (def xs @[])
      (var start nil)
      (each b code
        (def at ((parser/where p) 0))
        (parser/byte p b)
        (when (and (nil? start) (not (empty? ((parser/state p) :delimiters)))) (set start at))
        (when (= :error (parser/status p)) (error (parser/error p)))
        (while (parser/has-more p)
          (array/push xs [(parser/produce p) (or start ((parser/where p) 0)) ((parser/where p) 0)])
          (set start nil)))
      (parser/eof p)
      (when (= :error (parser/status p)) (error "incomplete"))
      (while (parser/has-more p) (array/push xs [(parser/produce p) (or start 1) ((parser/where p) 0)]))
      xs))
  (when ok
    (var first nil)
    (var calls 0)
    (var lines 0)
    (defn walk [x]
      (when (tuple? x)
        (when (and (= 'bash (get x 0)) (= :parens (tuple/type x)))
          (++ calls)
          (when (nil? first) (set first (if (string? (get x 1)) (get x 1) ""))))
        (each y x (walk y))))
    (each [f from to] forms
      (def before calls)
      (walk f)
      (when (> calls before) (+= lines (inc (- to from)))))
    (when (and (pos? calls) (>= (* 2 lines) cell-lines))
      {:first first :count calls :lines lines :cell-lines cell-lines})))

(defn make
  "An empty chat; its cells' images draw with protocol `image-protocol` (nil: placeholders)."
  [&opt image-protocol]
  @{:entries @[] :scroll 0 :expanded false :unseen 0 :seen-n 0 :seen-last 0 :image-protocol image-protocol})

(defn add
  "Append an entry (a table with :kind) and return it."
  [chat entry]
  (put entry :version 0)
  (array/push (chat :entries) entry)
  # A window scrolled back keeps its place and counts what it has not seen.
  (when (pos? (chat :scroll)) (update chat :unseen inc))
  entry)

(defn- touch [entry] (update entry :version inc) entry)

(defn toggle-open
  "Expand a cell's card to every row of its result, or collapse it again (a click)."
  [entry]
  (update entry :open not)
  (touch entry))

(defn toggle-diffs
  ```Flip a cell's edit diffs from the view's level (a click on a summary
  line): shown expanded while the view is collapsed, or the other way.```
  [entry]
  (update entry :diffs-toggled not)
  (touch entry))

(defn reset-blocks
  "Put every cell's diffs back at the view's level (the expansion key flipped it)."
  [chat]
  (each e (chat :entries)
    (when (e :diffs-toggled) (put e :diffs-toggled nil) (touch e))))

(defn notice
  "Append a status row in theme role `role`."
  [chat text role]
  (add chat @{:kind :notice :text text :role role}))

(defn- end-stream [chat]
  (when-let [e (last (chat :entries))]
    (when (and (= (e :kind) :assistant) (e :streaming)) (put e :streaming false) (touch e))))

(defn- find-call [chat id]
  (find |(and (= ($ :kind) :call) (= ($ :id) id)) (reverse (chat :entries))))

(defn apply-event
  ```Fold one stream event (its wire payload) into the chat. Events that are
  not rows (queue, model and todo updates) change nothing here.```
  [chat d]
  (case (d :type)
    # A streamed reply: its text deltas, and each call once its block ends
    # (the snapshot's last tool call).
    "message_update"
    (case (get-in d [:assistantMessageEvent :type])
      "text_delta" (let [e (last (chat :entries)) delta (get-in d [:assistantMessageEvent :delta])]
                     (if (and e (= (e :kind) :assistant) (e :streaming))
                       (do (put e :text (string (e :text) delta)) (touch e))
                       (add chat @{:kind :assistant :text delta :streaming true})))
      "toolcall_end" (when-let [call (last (filter |(= ($ :type) "toolCall") (get-in d [:message :content] [])))]
                       (end-stream chat)
                       (def code (get-in call [:arguments :code]))
                       (add chat @{:kind :call :id (call :id) :code (if (string? code) code "")}))
      nil)
    "message_end" (when (= (get-in d [:message :role]) "assistant") (end-stream chat))
    "tool_execution_end"
    (let [details (get-in d [:result :details] {})
          r {:status (details :status) :value (details :result) :error (details :error) :output (details :stdout)
             :images (map |(table ;(kvs $)) (or (details :images) [])) :image-protocol (chat :image-protocol)
             :returned (details :result) :diffs (details :diffs) :bash-commands (details :bashCommands)}]
      (if-let [e (find-call chat (d :toolCallId))]
        (do (put e :result r) (touch e))
        (add chat @{:kind :call :id (d :toolCallId) :code "" :result r})))
    "agent_end" (do (end-stream chat)
                  (if-let [err (d :error)]
                    (notice chat (string "✖ the turn failed: " err) :error)
                    (notice chat (string "— " (d :stop)) :dim)))
    "retry" (notice chat (string/format "retrying (attempt %d in %.1fs): %s" (d :attempt) (d :delay) (d :error)) :warning)
    "notify" (notice chat (string "◆ " (d :text)) :notice)
    "compaction" (when (= (d :phase) "end") (notice chat (string "(compacted " (d :replaced) " earlier messages)") :dim))
    "session_crashed" (notice chat ;(notices/fault-row d))
    "session_recovered" (notice chat ;(notices/fault-row d))
    "session_failed" (notice chat ;(notices/fault-row d))
    "bash_start" (add chat @{:kind :bash :command (d :command) :excluded (d :excluded) :running true})
    # A running command's output as it comes; the card keeps its tail.
    "bash_output" (when-let [e (find |(and (= ($ :kind) :bash) ($ :running)) (reverse (chat :entries)))]
                    (def out (string (or (e :output) "") (d :chunk)))
                    (put e :output (if (> (length out) bash-card/live-tail)
                                     (string/slice out (- (length out) bash-card/live-tail))
                                     out))
                    (touch e))
    "bash_end" (let [e (find |(and (= ($ :kind) :bash) ($ :running) (= ($ :command) (d :command))) (reverse (chat :entries)))
                     card (or e (add chat @{:kind :bash :command (d :command) :excluded (d :excluded)}))]
                 (merge-into card {:running false :output (d :output) :exit-code (d :exitCode)
                                   :cancelled (d :cancelled) :truncated (d :truncated)})
                 (touch card))
    "question_open" (notice chat (string "? " (d :question)) :notice)
    nil))

(defn- content-text [content]
  (cond (string? content) content
        (indexed? content) (string/join (keep |(when (= ($ :type) "text") ($ :text)) content) "")
        ""))

(defn load-messages
  ```Add the rows of an attach snapshot's display messages
  ([{:entryId :message}], oldest first): prompts, replies, cells and their
  results, compaction summaries.```
  [chat rows]
  (each {:message m} rows
    (case (m :role)
      "user" (add chat @{:kind :user :text (content-text (m :content))})
      "assistant" (do
                    (def t (content-text (m :content)))
                    (unless (empty? t) (add chat @{:kind :assistant :text t :streaming false}))
                    (when (indexed? (m :content))
                      (each b (m :content)
                        (when (= (b :type) "toolCall")
                          (def code (get-in b [:arguments :code]))
                          (add chat @{:kind :call :id (b :id) :code (if (string? code) code "")})))))
      "toolResult" (when-let [e (find-call chat (m :toolCallId))]
                     (def details (if (dictionary? (m :details)) (m :details) {}))
                     (put e :result {:status (if (m :isError) "error" "ok") :output (content-text (m :content))
                                     :returned (details :result)
                                     :diffs (details :diffs) :bash-commands (details :bashCommands)
                                     :images (if (indexed? (m :content))
                                               (seq [b :in (m :content) :when (= (b :type) "image")] (table ;(kvs b)))
                                               [])
                                     :image-protocol (chat :image-protocol)})
                     (touch e))
      "bashExecution" (add chat @{:kind :bash :command (m :command) :excluded (m :excludeFromContext)
                                  :output (m :output) :exit-code (m :exitCode) :cancelled (m :cancelled)
                                  :truncated (m :truncated)})
      "compactionSummary" (notice chat "(earlier messages were compacted)" :dim)
      # A tree move's summary of the branch it left, as the model reads it.
      "branchSummary" (notice chat (string "branch summary: " (m :summary)) :dim)
      "custom" (notice chat (content-text (m :content)) :dim)
      nil)))

(defn- indent-lines [lines prefix]
  (map |[[prefix nil] ;$] lines))

(defn render-entry
  "An entry's lines at `w` columns (`expanded` shows every result row)."
  [entry w expanded]
  (case (entry :kind)
    :splash [[["Prime Agent" :brand] ["  " nil] [(string (entry :cwd) " · " (entry :model)) :dim]]
             [["Enter sends · /help lists commands · Ctrl-C aborts a turn · Ctrl-D quits" :dim]]]
    :user (indent-lines (width/wrap-text (width/clean (entry :text)) (- w 2) :user) "› ")
    :assistant (markdown/render (entry :text) w)
    :call (let [code (string/trimr (width/clean (or (entry :code) "")))
                # The edit diffs follow the view's expansion, flipped by a
                # click on their summary, never by one elsewhere on the card.
                diffs (cell-diffs/lines (get-in entry [:result :diffs]) w (not= (truthy? expanded) (truthy? (entry :diffs-toggled))))
                expanded (or expanded (entry :open))
                code-lines (mapcat |(width/wrap-line $ (- w 2)) (highlight/highlight code "janet"))]
            # A cell of mostly `bash` calls is titled by its first command.
            [(if-let [b (bash-outline code)]
               [["▸ bash  " :call-title]
                [(string/join (filter |(not (empty? $)) (string/split " " (string/replace-all "\n" " " (b :first)))) " ") :text]
                ;(if (> (b :count) 1) [[(string "  +" (dec (b :count)) " more") :dim]] [])]
               [["▸ eval" :call-title]])
             ;(indent-lines (if (empty? code) [] code-lines) "  ")
             # The files the cell edited, after a spacer row behind its code.
             ;(if (or (empty? diffs) (empty? code)) diffs [[[" " nil]] ;diffs])
             ;(if-let [r (entry :result)]
                # The printed output, then the value or the error on a line of
                # its own, in the result's tone.
                (let [tone (if (= (r :status) "ok") :result-ok :result-error)
                      out (or (r :output) "")
                      v (or (r :value) (r :error) "")
                      apart (and (not (empty? out)) (not (empty? v)) (not (string/has-suffix? "\n" out)))
                      body (string/trimr (width/clean (string out (if apart "\n" "") v)))
                      rows (width/wrap-text body (- w 2) tone)
                      cut (- (length rows) collapsed-result-lines)]
                  (indent-lines [;(if (or expanded (<= cut 0)) rows
                                    [;(take collapsed-result-lines rows)
                                     [[(string "… " cut " more lines (Ctrl+O shows all)") :dim]]])
                                 ;(mapcat |(images/lines $ (- w 2) (r :image-protocol)) (or (r :images) []))]
                                "  "))
                [[["  …" :dim]]])])
    :notice (width/wrap-text (width/clean (entry :text)) w (entry :role))
    # The cache's hit rate rides along only while the row fits on one line.
    :run-summary (let [full (when-let [hit (entry :cache-hit)] (string/format "%s · %d%% cached" (entry :text) (math/round hit)))]
                   (width/wrap-text (if (and full (<= (width/str-width full) w)) full (entry :text)) w :dim))
    :bash (bash-card/render entry w)
    (errorf "no renderer for chat entry kind %v" (entry :kind))))

(defn lines-of
  "An entry's lines at `w`, from its cache when neither it nor the width changed."
  [entry w expanded]
  (def key [w (entry :version) expanded])
  (if (= key (get entry :cache-key)) (entry :cache)
    (let [ls (render-entry entry w expanded)]
      (put entry :cache-key key)
      (put entry :cache ls)
      ls)))

(defn view
  ```The `h` rows of the chat at `w` columns that the window shows, its
  scroll offset (rows up from the end) clamped to the history. Entries are
  separated by one blank row, and only entries the window reaches are
  rendered. Returns {:lines :at-top :owners}, :owners the entry each line
  belongs to (nil for a separator).```
  [chat w h]
  (def entries (chat :entries))
  (def n (length entries))
  (def expanded (chat :expanded))
  # A window scrolled back keeps its place: what was added below it since
  # the last view (new entries, a reply that grew) moves the offset with it.
  (when (and (pos? (chat :scroll)) (= w (chat :seen-w)) (= expanded (chat :seen-expanded)))
    (def seen (chat :seen-n))
    (var delta 0)
    (when (pos? seen)
      (+= delta (- (length (lines-of (entries (dec seen)) w expanded)) (chat :seen-last))))
    (for j seen n (+= delta (inc (length (lines-of (entries j) w expanded)))))
    (update chat :scroll + delta))
  (put chat :seen-w w)
  (put chat :seen-h h)
  (put chat :seen-expanded expanded)
  (put chat :seen-n n)
  (put chat :seen-last (if (pos? n) (length (lines-of (last entries) w expanded)) 0))
  (def want (+ h (chat :scroll)))
  (def rows @[])
  (def owners @[])
  (var i (dec n))
  (while (and (>= i 0) (< (length rows) want))
    (def ls (lines-of (entries i) w expanded))
    (unless (empty? rows) (array/insert rows 0 @[]) (array/insert owners 0 nil))
    (array/insert rows 0 ;ls)
    (array/insert owners 0 ;(array/new-filled (length ls) (entries i)))
    (-- i))
  (def at-top (< i 0))
  (when (and at-top (< (length rows) want))
    (put chat :scroll (max 0 (- (length rows) h))))
  (def end (- (length rows) (chat :scroll)))
  {:lines (array/slice rows (max 0 (- end h)) (max 0 end)) :at-top (and at-top (<= (- end h) 0))
   :owners (array/slice owners (max 0 (- end h)) (max 0 end))})

(defn scroll
  "Scroll the window by `n` rows (positive: back into the history); 0 rows back follows the end again."
  [chat n]
  (put chat :scroll (max 0 (+ (chat :scroll) n)))
  (when (zero? (chat :scroll)) (put chat :unseen 0))
  chat)

(defn jump-prompt
  ```Move the window as pa-tui's prompt jump (view/navigation.rs) does, at
  the width and height it was last viewed at: `direction` :previous puts the
  last prompt starting above the window's first row at its top, :next the
  first one starting below it; a prompt the window at the end already shows
  cannot reach the top, so :next goes back to following the end instead.
  Returns true when the window moved.```
  [chat direction]
  (def w (chat :seen-w))
  (when w
    (def h (chat :seen-h))
    (def expanded (chat :expanded))
    (def starts @[])
    (var total 0)
    (each e (chat :entries)
      (unless (zero? total) (++ total))
      (when (= (e :kind) :user) (array/push starts total))
      (+= total (length (lines-of e w expanded))))
    (def max-top (max 0 (- total h)))
    (def top (max 0 (- max-top (chat :scroll))))
    (def target (case direction
                  :previous (last (filter |(< $ top) starts))
                  :next (find |(> $ top) starts)))
    (cond
      (and target (< target max-top)) (do (put chat :scroll (- max-top target)) true)
      (and (= direction :next) (pos? (chat :scroll))) (do (scroll chat (- (chat :scroll))) true)
      false)))
