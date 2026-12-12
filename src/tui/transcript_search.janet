# Transcript search (pa-tui `view/search.rs`, `session_ui/transcript_search.rs`,
# `app.transcript.search`, Alt+/): a one-row bar over the editor. Typing
# filters as it goes (case folded); every match the window shows is lit and
# the current one stands out; the next and previous keys (Down/Ctrl+N,
# Up/Ctrl+P) move the window to a match, wrapping. The bar searches each
# entry as it renders with everything shown, so a match inside a collapsed
# cell result counts, and the current match's card opens while it is
# current. The first match is the nearest at or above the window's last
# entry. Esc puts the window and every card it opened back; Enter keeps the
# window at the match. `tui transcript search` reports each outcome once a
# run (jumped, cancelled, no_match; the steps taken, whether a card was
# opened; the history is the attach's whole transcript, "complete").

(import ./width :as width)
(import ./keybindings :as kb)
(import ./chat :as chat)
(import ./screens :as screens)
(import ./theme :as theme)

(kb/define "app.transcript.search" ["alt+/"] "Search the conversation")
(kb/define "app.transcript.searchNext" ["down" "ctrl+n"] "Transcript search: next match" :search)
(kb/define "app.transcript.searchPrevious" ["up" "ctrl+p"] "Transcript search: previous match" :search)

(def placeholder "The empty bar's placeholder." "Search the conversation")

(defn- line-text [line] (string ;(map |(string (first $)) line)))

(defn- occurrences
  "The byte offsets of `q` (folded) in `text` (folded), not overlapping."
  [text q]
  (def out @[])
  (var i (string/find q text))
  (while i (array/push out i) (set i (string/find q text (+ i (length q)))))
  out)

(defn hits
  ```Every match of `query` in `chat`'s entries rendered at `w` columns with
  everything shown: [entry-index row byte] in transcript order.```
  [chat w query]
  (def q (string/ascii-lower query))
  (if (empty? q) @[]
    (seq [[e entry] :pairs (chat :entries)
          [r line] :pairs (chat/render-entry entry w true)
          start :in (occurrences (string/ascii-lower (line-text line)) q)]
      [e r start])))

(defn- entry-starts
  # Each entry's first row in the window's full history at width `w`, and the total.
  [chat w]
  (var total 0)
  (def starts (seq [e :in (chat :entries)]
                (unless (zero? total) (++ total))
                (def at total)
                (+= total (length (chat/lines-of e w (chat :expanded))))
                at))
  [starts total])

(defn- close-opened [self]
  (when-let [e (self :opened)]
    (put e :open (self :opened-was))
    (update e :version inc)
    (put self :opened nil)))

(defn- land
  # Show the current match: its collapsed card opens, and the window puts
  # its row in the middle.
  [self app]
  (def c (app :chat))
  (def [e r] (self :current))
  (def entry ((c :entries) e))
  (unless (= entry (self :opened))
    (close-opened self)
    (when (and (= (entry :kind) :call) (not (entry :open)) (not (c :expanded)))
      (put self :opened entry)
      (put self :opened-was (entry :open))
      (put self :revealed true)
      (put entry :open true)
      (update entry :version inc)))
  (def w (c :seen-w))
  (def h (c :seen-h))
  (def [starts total] (entry-starts c w))
  (def top (max 0 (- (+ (starts e) r) (div h 2))))
  (put c :scroll (max 0 (min (- total h top) (max 0 (- total h))))))

(defn- requery [self app]
  (def c (app :chat))
  (close-opened self)
  (put self :hits (hits c (c :seen-w) (self :query)))
  (def all (self :hits))
  (def anchor (self :anchor))
  # The nearest at or above the window's last entry, else the first below it.
  (put self :current (or (last (filter |(<= ($ 0) anchor) all)) (first all)))
  (if (self :current) (land self app) (put c :scroll (self :origin))))

(defn- report [self app outcome]
  (unless (get-in app [:search-reported outcome])
    (put-in app [:search-reported outcome] true)
    (screens/effect app :track "tui transcript search"
                    {:outcome outcome :steps (self :steps) :revealed (truthy? (self :revealed)) :history "complete"})))

(defn current-row
  ```The open search's current match as the window shows it: [window-line
  byte length] for a window of `h` rows at `w` columns, or nil.```
  [app]
  (when-let [self (screens/named app "transcript-search")
             [e r start] (self :current)]
    (def c (app :chat))
    (def w (c :seen-w))
    (def h (c :seen-h))
    (def [starts total] (entry-starts c w))
    (def top (max 0 (- total h (c :scroll))))
    [(- (+ (starts e) r) top) start (length (self :query))]))

(defn paint
  ```Light the open search's matches on the chat window's `lines` drawn from
  screen row `top` of `scr`; the current match stands out.```
  [app scr top lines]
  (when-let [self (screens/named app "transcript-search")
             _ (not (empty? (self :query)))]
    (def q (string/ascii-lower (self :query)))
    (def current (current-row app))
    (eachp [i line] lines
      (def text (line-text line))
      (def cells ((scr :cells) (+ top i)))
      (each start (occurrences (string/ascii-lower text) q)
        (def from (width/str-width (string/slice text 0 start)))
        (def to (+ from (width/str-width (string/slice text start (+ start (length q))))))
        # The current match: reversed in the accent, the others in the selection's colours.
        (def style (if (and current (= (current 0) i) (= (current 1) start))
                     (string (or (theme/style :accent-bold) "1") ";7")
                     (theme/style :selected)))
        (for col from (min to (length cells))
          (put cells col [((cells col) 0) style]))))))

(screens/register "transcript-search"
  (fn [app _]
    (def c (app :chat))
    (def owners (get-in app [:regions :owners] []))
    (def entries (c :entries))
    @{:query "" :hits @[] :current nil :steps 0 :origin (c :scroll)
      # The window's last entry: the first match is the nearest at or above it.
      :anchor (or (when-let [e (last (filter truthy? owners))] (index-of e entries)) (dec (length entries)))
      :render
      (fn search-render [self app w h]
        (def km (app :keymap))
        (def total (length (self :hits)))
        (def status (unless (empty? (self :query))
                      (if (zero? total) ["no match" :warning]
                        [(string (inc (index-of (self :current) (self :hits))) " of " total) :dim])))
        (def keys (filter truthy? [(when (pos? total) (when-let [k (kb/hint km "app.transcript.searchNext")] (string k " next")))
                                   (when (pos? total) (when-let [k (kb/hint km "app.transcript.searchPrevious")] (string k " prev")))
                                   (when-let [k (kb/hint km "tui.select.cancel")] (string k " close"))]))
        [(screens/spread w [[" / " :accent] (if (empty? (self :query)) [placeholder :dim] [(self :query) :text]) ["▏" :accent]]
                         [;(if status [status ["  " nil]] []) [(string/join keys " · ") :dim]])])
      :key
      (fn search-key [self app k]
        (def km (app :keymap))
        (def total (length (self :hits)))
        (cond
          (or (= k "ctrl+c") (kb/bound? km "tui.select.cancel" k) (kb/bound? km "tui.select.confirm" k))
          (let [jumped (and (kb/bound? km "tui.select.confirm" k) (self :current))]
            (unless jumped
              (close-opened self)
              (put (app :chat) :scroll (self :origin)))
            (report self app (cond jumped "jumped" (and (not (empty? (self :query))) (zero? total)) "no_match" "cancelled"))
            :close)
          (or (kb/bound? km "app.transcript.searchNext" k) (kb/bound? km "app.transcript.searchPrevious" k))
          (when (pos? total)
            (def at (index-of (self :current) (self :hits)))
            (def d (if (kb/bound? km "app.transcript.searchNext" k) 1 -1))
            (put self :current ((self :hits) (mod (+ at d) total)))
            (update self :steps inc)
            (land self app))
          (= k "backspace")
          (unless (empty? (self :query))
            (put self :query (string/slice (self :query) 0 (- (length (last (width/graphemes (self :query)))))))
            (requery self app))
          (and (dictionary? k) (k :paste))
          (do (put self :query (string (self :query) (first (string/split "\n" (k :paste))))) (requery self app))
          (and (string? k) (= 1 (length (width/graphemes k))))
          (do (put self :query (string (self :query) k)) (requery self app))
          nil))}))

(put screens/actions "app.transcript.search"
     (fn [app] (if (get-in app [:chat :seen-w]) (do (screens/open app "transcript-search") true) false)))
