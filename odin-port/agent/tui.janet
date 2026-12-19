# Full-screen terminal projection of the daemon protocol (`prime-odin tui`).
# Behaviour is pure functions over one state table, so it is testable without a terminal:
#   (tui-keys pending bytes) -> [keys rest]   terminal input decoded to keys
#   (tui-key state key) -> action?            editing, history, picker; I/O is left to the loop
#   (tui-message state message)               applies one daemon protocol message
#                                             (agent/daemon.janet event-message)
#   (tui-history state message)               the earlier transcript (daemon "history")
#   (tui-answer state text) -> request?       the typed answer to the open question
#   (tui-render state) -> {:lines [[style text]...] :cursor [row col]}
#   (tui-frame render) -> bytes for the terminal
# The terminal itself is native (native/terminal, -size, -read). Model output never
# reaches the terminal raw: tui-sanitize escapes every control character first.

(def- styles {:user "\e[1m" :thinking "\e[2;3m" :tool "\e[36m" :failed "\e[31m" :question "\e[1;33m"
              :info "\e[2m" :error "\e[31m" :status "\e[7m" :selected "\e[7m"
              :heading "\e[1m" :heading1 "\e[1;4m" :bold "\e[1m" :italic "\e[3m" :code "\e[32m"
              :tool-body "\e[2m"})

# --- Text: UTF-8, sanitizing, width, wrapping ---

(defn- char-width [cp]
  (cond
    (or (<= 0x300 cp 0x36f) (<= 0x200b cp 0x200f) (<= 0xfe00 cp 0xfe0f)) 0
    (or (<= 0x1100 cp 0x115f) (<= 0x2e80 cp 0xa4cf) (<= 0xac00 cp 0xd7a3) (<= 0xf900 cp 0xfaff)
        (<= 0xfe30 cp 0xfe4f) (<= 0xff00 cp 0xff60) (<= 0xffe0 cp 0xffe6) (<= 0x1f300 cp 0x1f64f)
        (<= 0x1f900 cp 0x1f9ff) (<= 0x20000 cp 0x3fffd)) 2
    1))

# [text width byte-offset] per character of sanitized (valid UTF-8) text.
(defn- glyphs [s]
  (def out @[])
  (var i 0)
  (while (< i (length s))
    (def [cp n] (or (utf8-at s i) [0xfffd 1]))
    (array/push out [(string/slice s i (+ i n)) (char-width cp) i])
    (+= i n))
  out)

(defn tui-width [s] (sum (map |($ 1) (glyphs s))))

(defn- join-glyphs [gs from to] (string/join (map first (array/slice gs from to))))

# [from to] glyph ranges of one line's rows of at most width columns: words wrap at
# spaces (the space at a break is dropped), longer words are cut.
(defn- wrap-ranges [gs width]
  (def out @[])
  (var start 0)
  (var more true)
  (while more
    (var w 0)
    (var end start)
    (var space nil)
    (while (and (< end (length gs)) (<= (+ w ((gs end) 1)) width))
      (when (= " " ((gs end) 0)) (set space end))
      (+= w ((gs end) 1))
      (++ end))
    (if (= end (length gs))
      (do (array/push out [start end]) (set more false))
      (let [cut (cond (= " " ((gs end) 0)) end
                      (and space (> space start)) space
                      (= end start) (+ start 1)
                      end)]
        (array/push out [start cut])
        (set start (if (and (< cut (length gs)) (= " " ((gs cut) 0))) (+ cut 1) cut)))))
  out)

# Lines of at most width columns: words wrap at spaces, longer words are cut.
(defn tui-wrap [text width]
  (def out @[])
  (each line (string/split "\n" text)
    (def gs (glyphs line))
    (each [from to] (wrap-ranges gs width) (array/push out (join-glyphs gs from to))))
  out)

# The text cut to width columns, marked with an ellipsis when shortened.
(defn tui-truncate [text width]
  (if (<= (tui-width text) width)
    text
    (let [gs (glyphs text)]
      (var w 0)
      (var end 0)
      (while (<= (+ w ((gs end) 1)) (- width 1)) (+= w ((gs end) 1)) (++ end))
      (string (join-glyphs gs 0 end) "…"))))

# --- State ---

(defn tui-state [options]
  # options: {:session :provider :model}; size is [columns rows]
  @{:session (options :session) :provider (options :provider) :model (options :model)
    :size [80 24] :entries @[] :transcripts @{} :input "" :cursor 0
    :history @[] :history-at nil :draft "" :scroll 0 :mode :idle :picker nil
    :usage (usage) :last-status nil})

# The transcript keeps the newest max-entries entries (each render lays out all of them):
# a long session, or a cell pinging the user, cannot grow it without bound.
(def tui-max-entries 2000)

(defn tui-add [state kind text &opt fields]
  (def entry (merge @{:kind kind :text (buffer text)} (or fields {})))
  (def entries (state :entries))
  (array/push entries entry)
  (when (> (length entries) tui-max-entries)
    (array/remove entries 0 (- (length entries) tui-max-entries)))
  entry)

(defn- append-delta [state kind delta]
  (def last-entry (last (state :entries)))
  (if (and last-entry (= kind (last-entry :kind)))
    (buffer/push (last-entry :text) delta)
    (tui-add state kind delta)))

(defn- tool-summary [text]
  (def lines (filter |(not (empty? (string/trim $))) (string/split "\n" (or text ""))))
  (def head (string/trim (or (first lines) "")))
  (if (> (length lines) 1) (string head "  (+" (- (length lines) 1) " lines)") head))

# A tool's full result as its expanded card shows it (bounded).
(def- max-tool-text (* 64 1024))
(defn- tool-full [text]
  (def text (or text ""))
  (if (<= (length text) max-tool-text) text (string (string/slice text 0 max-tool-text) "\n…")))

# The earlier transcript of a reopened or attached session (agent/daemon.janet "history"),
# placed before what this client shows of it.
(defn tui-history [state message]
  (def rows (or (message :entries) []))
  (unless (empty? rows)
    (def before @[])
    (each row rows
      (array/push before
        (case (row :kind)
          "user" @{:kind :user :text (buffer (row :text))}
          "tool" @{:kind :tool :name (row :name) :state (if (row :error) :failed :ok)
                   :text (buffer (tool-summary (row :text))) :full (tool-full (row :text))}
          @{:kind :text :text (buffer (row :text))})))
    (def total (or (message :total) (length rows)))
    (array/insert before 0 @{:kind :info :text (buffer (if (> total (length rows))
                                                         (string "[earlier history: the last " (length rows) " of " total " entries]")
                                                         "[earlier history]"))})
    (array/push before @{:kind :info :text (buffer "[end of earlier history]")})
    (array/insert (state :entries) 0 ;before))
  state)

# The open ask's question (agent/daemon.janet "question" with :items), shown in turn.
(defn- show-ask-item [state]
  (def q (state :question))
  (def m (q :message))
  (def item ((m :items) (q :at)))
  (tui-add state :question (string (ask-item-text m (q :at)) "\nAnswer: " (ask-item-hint item) "; Esc declines.")))

# The answer typed for the open question: nil while an ask's form has more questions (or
# the line did not fit; the error is shown), else the answer request to send.
(defn tui-answer [state text]
  (def q (state :question))
  (def m (q :message))
  (if (and (= "ask" (q :kind)) (m :items))
    (match (ask-item-line m (q :at) text)
      [:error why] (do (tui-add state :error why) nil)
      [:decline] (do (tui-add state :user "answer: (declined)") {:type "answer" :id (q :id) :answer nil})
      [:answer values note]
      (do
        (tui-add state :user (string "answer: " (string/join values ", ") (if note (string " # " note) "")))
        (array/push (q :answers) values)
        (when note (array/push (q :notes) {:item (q :at) :choice (first values) :note note}))
        (if (< (+ 1 (q :at)) (length (m :items)))
          (do (put q :at (+ 1 (q :at))) (show-ask-item state) nil)
          (ask-answer-request m (q :answers) (q :notes)))))
    (do (tui-add state :user (string "answer: " text)) {:type "answer" :id (q :id) :answer text})))

(defn tui-message [state message]
  (case (message :type)
    "text" (when (message :delta) (append-delta state :text (message :delta)))
    "thinking" (when (message :delta) (append-delta state :thinking (message :delta)))
    "tool" (tui-add state :tool "" {:name (message :name) :state :running})
    "tool-result"
    (let [entry (or (find |(and (= :tool ($ :kind)) (= :running ($ :state)) (= (message :name) ($ :name)))
                          (reverse (state :entries)))
                    (tui-add state :tool "" {:name (message :name)}))]
      (put entry :state (if (message :error) :failed :ok))
      (put entry :full (tool-full (message :text)))
      (put entry :text (buffer (tool-summary (message :text)))))
    "done"
    (do
      (when-let [u (message :usage)]
        (put state :usage (add-usage (state :usage) (usage ;(kvs u)))))
      (put state :last-status (message :status))
      (if (= "aborted" (message :status))
        (tui-add state :info "[cancelled]")
        (do
          (when (message :error) (tui-add state :error (message :error)))
          (unless (= "complete" (message :status)) (tui-add state :info (string "[" (message :status) "]"))))))
    "error" (tui-add state :error (string (message :error)))
    "compaction" (when-let [line (compaction-line message)] (tui-add state :info line))
    # A cell's ping to the user (agent-send :to 'user).
    "notify" (tui-add state (if (= "error" (message :level)) :error :info)
                      (string "[" (message :level) "] " (message :message)))
    # A question the human answers in the input line (agent/daemon.janet); its text is
    # untrusted and shown escaped like everything else.
    # The input line is cleared when a question opens or closes, so an answer is only what
    # was typed after its own question was shown (never text meant for an earlier one), and
    # keys typed after a question closed are dropped until the next opens or the turn ends.
    "question"
    (do
      (put state :question @{:id (message :id) :kind (message :kind) :send (message :send)
                             :message message :at 0 :answers @[] :notes @[]})
      (put state :input "")
      (put state :cursor 0)
      (put state :locked nil)
      (if (and (= "ask" (message :kind)) (message :items))
        (do
          (when (message :context) (tui-add state :question (message :context)))
          (show-ask-item state))
        (tui-add state :question
                 (string (message :text)
                         (if-let [choices (message :choices)] (string "\nchoices: " (string/join choices " | ")) "")
                         (if (= "confirm" (message :kind)) "\nType yes to approve." "\nType your answer.")))))
    "question-closed"
    (when (= (message :id) (get-in state [:question :id]))
      (put state :question nil)
      (put state :input "")
      (put state :cursor 0)
      (put state :locked true)
      (tui-add state :info (string "[question " (message :status) "]")))
    "answer-refused" (tui-add state :error (string "answer refused: " (message :error)))
    nil)
  state)

# --- Input decoding ---

(def- escape-keys
  {"[A" :up "[B" :down "[C" :right "[D" :left "[H" :home "[F" :end "OA" :up "OB" :down
   "OC" :right "OD" :left "OH" :home "OF" :end "[1~" :home "[7~" :home "[4~" :end "[8~" :end
   "[3~" :delete "[5~" :page-up "[6~" :page-down})

(def- control-keys
  {"\r" :enter "\n" :newline "\x7f" :backspace "\x08" :backspace "\x01" :home "\x05" :end
   "\x03" :ctrl-c "\x04" :ctrl-d "\x0b" :kill-end "\x15" :kill-start "\x17" :kill-word
   "\x0c" :redraw "\x0f" :sessions "\x02" :left "\x06" :right "\x10" :up "\x0e" :down
   "\x14" :toggle-tools})

# Pasted text is inserted as text: line breaks kept, other controls shown escaped.
(defn- paste-text [s]
  (tui-sanitize (string/replace-all "\r" "\n" (string/replace-all "\r\n" "\n" s))))

# Length of a complete UTF-8 prefix of s (a sequence split across reads waits).
(defn- complete-prefix [s]
  (var cut (length s))
  (for back 1 (min 4 (+ 1 (length s)))
    (def i (- (length s) back))
    (when (>= i 0)
      (def b (s i))
      (when (>= b 0xc0)
        (def need (cond (< b 0xe0) 2 (< b 0xf0) 3 4))
        (when (< back need) (set cut i))
        (break))
      (when (< b 0x80) (break))))
  cut)

# Decodes terminal input into keys (keywords, or strings of text to insert); returns
# [keys rest], rest being an incomplete sequence to prepend to the next read.
(defn tui-keys [pending bytes]
  (def s (string pending bytes))
  (def keys @[])
  (var i 0)
  (var rest "")
  (while (< i (length s))
    (def b (s i))
    (cond
      (string/has-prefix? "\e[200~" (string/slice s i (min (length s) (+ i 6))))
      (if-let [end (string/find "\e[201~" s (+ i 6))]
        (do (array/push keys (paste-text (string/slice s (+ i 6) end))) (set i (+ end 6)))
        (do (set rest (string/slice s i)) (set i (length s))))
      (= b 27)
      (cond
        (= (+ i 1) (length s)) (do (array/push keys :escape) (++ i))
        (= 13 (s (+ i 1))) (do (array/push keys :newline) (+= i 2))
        (index-of (s (+ i 1)) [(chr "[") (chr "O")])
        (do
          # CSI/SS3: parameters up to a final byte in @..~
          (var j (+ i 2))
          (while (and (< j (length s)) (not (<= 0x40 (s j) 0x7e))) (++ j))
          (if (>= j (length s))
            (do (set rest (string/slice s i)) (set i (length s)))
            (do
              (when-let [key (escape-keys (string/slice s (+ i 1) (+ j 1)))] (array/push keys key))
              (set i (+ j 1)))))
        (+= i 2)) # Alt-<key>: unbound
      (< b 32)
      (do (when-let [key (control-keys (string/from-bytes b))] (array/push keys key)) (++ i))
      (= b 0x7f) (do (array/push keys :backspace) (++ i))
      (do
        (var j i)
        (while (and (< j (length s)) (>= (s j) 32) (not= (s j) 0x7f)) (++ j))
        (def text (string/slice s i j))
        (def cut (if (= j (length s)) (complete-prefix text) (length text)))
        (unless (zero? cut) (array/push keys (tui-sanitize (string/slice text 0 cut))))
        (when (< cut (length text)) (set rest (string/slice text cut)))
        (set i j))))
  [keys rest])

# --- Editing ---

(defn- prev-boundary [s i]
  (var j (- i 1))
  (while (and (> j 0) (= 0x80 (band (s j) 0xc0))) (-- j))
  (max 0 j))

(defn- next-boundary [s i]
  (var j (+ i 1))
  (while (and (< j (length s)) (= 0x80 (band (s j) 0xc0))) (++ j))
  (min (length s) j))

(defn- line-start [s i] (if-let [nl (last (string/find-all "\n" (string/slice s 0 i)))] (+ nl 1) 0))
(defn- line-end [s i] (or (string/find "\n" s i) (length s)))

(defn- set-input [state text cursor]
  (put state :input text)
  (put state :cursor (max 0 (min cursor (length text)))))

(defn- edit [state from to &opt insert]
  (def s (state :input))
  (set-input state (string (string/slice s 0 from) (or insert "") (string/slice s to))
             (+ from (length (or insert "")))))

(defn- glyph-column [s from to] (length (glyphs (string/slice s from to))))

# Moves to the same column on the line starting at start.
(defn- to-column [s start column]
  (def end (line-end s start))
  (var i start)
  (repeat column (when (< i end) (set i (next-boundary s i))))
  i)

(defn- recall [state step]
  (def history (state :history))
  (def at (state :history-at))
  (def target (+ (or at (length history)) step))
  (when (<= 0 target (length history))
    (when (nil? at) (put state :draft (state :input)))
    (def text (if (= target (length history)) (state :draft) (history target)))
    (put state :history-at (if (= target (length history)) nil target))
    (set-input state text (length text))))

(defn- vertical [state step]
  (def s (state :input))
  (def i (state :cursor))
  (def start (line-start s i))
  (def column (glyph-column s start i))
  (cond
    (and (< step 0) (> start 0))
    (put state :cursor (to-column s (line-start s (- start 1)) column))
    (and (> step 0) (< (line-end s i) (length s)))
    (put state :cursor (to-column s (+ 1 (line-end s i)) column))
    (recall state step)))

(defn- command [state text]
  (def [name arg] (string/split " " (string/trim text) 0 2))
  (case name
    "/exit" [:exit]
    "/quit" [:exit]
    "/sessions" [:sessions]
    "/session" (if (session-name? arg)
                 [:switch arg]
                 (do (tui-add state :error "usage: /session NAME (lowercase letters, digits, dashes)") nil))
    "/clear" (do (array/clear (state :entries)) nil)
    # Rust's /compact [instructions]: the rest of the line focuses the summary.
    "/compact" [:compact (string/trim (string/slice (string/trim text) 8))]
    (do (tui-add state :info "commands: /session NAME, /sessions (Ctrl-O), /compact [instructions], /clear, /exit") nil)))

(defn- picker-key [state key]
  (def picker (state :picker))
  (def n (length (picker :items)))
  (case key
    :up (put picker :index (max 0 (- (picker :index) 1)))
    :down (put picker :index (min (- n 1) (+ 1 (picker :index))))
    :enter (do (put state :picker nil) (when (pos? n) [:switch ((picker :items) (picker :index))]))
    :escape (put state :picker nil)
    :ctrl-c (put state :picker nil)
    :sessions (put state :picker nil)
    nil))

# An open ask (not a confirmation) takes an empty line (its recommended answer, or a
# decline) and Esc (declines).
(defn- asking? [state] (and (state :question) (= "ask" (get-in state [:question :kind]))))

# Applies one key; returns an action for the loop: [:submit text] [:decline] [:exit]
# [:sessions] [:switch name], or nil.
(defn tui-key [state key]
  (def s (state :input))
  (def i (state :cursor))
  (def action (cond
    (state :picker) (picker-key state key)
    (string? key) (do (edit state i i key) (put state :history-at nil) nil)
    (case key
      :newline (edit state i i "\n")
      :backspace (when (> i 0) (edit state (prev-boundary s i) i))
      :delete (when (< i (length s)) (edit state i (next-boundary s i)))
      :left (when (> i 0) (put state :cursor (prev-boundary s i)))
      :right (when (< i (length s)) (put state :cursor (next-boundary s i)))
      :home (put state :cursor (line-start s i))
      :end (put state :cursor (line-end s i))
      :up (vertical state -1)
      :down (vertical state 1)
      :kill-start (edit state (line-start s i) i)
      :kill-end (edit state i (if (= i (line-end s i)) (min (length s) (+ i 1)) (line-end s i)))
      :kill-word (do
                   (var j i)
                   (while (and (> j 0) (= 32 (s (- j 1)))) (-- j))
                   (while (and (> j 0) (not (index-of (s (- j 1)) [32 10]))) (-- j))
                   (edit state j i))
      :page-up (update state :scroll + (max 1 (- ((state :size) 1) 6)))
      :page-down (put state :scroll (max 0 (- (state :scroll) (max 1 (- ((state :size) 1) 6)))))
      :sessions [:sessions]
      :toggle-tools (do (put state :expanded (not (state :expanded))) nil)
      :escape (when (asking? state) [:decline])
      :ctrl-c (if (empty? s) [:exit] (do (set-input state "" 0) nil))
      :ctrl-d (cond (empty? s) [:exit] (< i (length s)) (edit state i (next-boundary s i)))
      :enter (let [text (string/trim s)]
               (cond
                 (and (empty? text) (asking? state)) [:submit ""]
                 (empty? text) nil
                 (do
                   (when (not= text (last (state :history))) (array/push (state :history) text))
                   (put state :history-at nil)
                   (set-input state "" 0)
                   (put state :scroll 0)
                   (if (string/has-prefix? "/" text) (command state text) [:submit text]))))
      nil)))
  (when (tuple? action) action))

# --- Rendering ---

# --- Markdown (model text): headings, fenced code, lists, **bold**, *italic*, `code` ---

# [plain spans]: the line without its inline markers and [from to style] byte spans.
(defn- inline-markdown [text]
  (def out @"")
  (def spans @[])
  (def n (length text))
  (var i 0)
  (while (< i n)
    (def c (text i))
    (def [marker style]
      (cond
        (= c (chr "`")) ["`" (styles :code)]
        (and (= c (chr "*")) (< (+ i 1) n) (= (text (+ i 1)) (chr "*"))) ["**" (styles :bold)]
        (= c (chr "*")) ["*" (styles :italic)]
        [nil nil]))
    (def inner (when marker (+ i (length marker))))
    (def close (when marker (string/find marker text inner)))
    (if (and close (> close inner)
             (or (= marker "`") (and (not= 32 (text inner)) (not= 32 (text (- close 1))))))
      (do
        (array/push spans [(length out) (+ (length out) (- close inner)) style])
        (buffer/push out (string/slice text inner close))
        (set i (+ close (length marker))))
      (do (buffer/push-byte out c) (++ i))))
  [(string out) spans])

# Rows of one markdown line: prefix on the first, rest (as wide) on the others.
(defn- styled-rows [text width style &opt prefix rest]
  (def prefix (or prefix ""))
  (def rest (or rest prefix))
  (def [plain spans] (inline-markdown text))
  (def gs (glyphs plain))
  (def at |(if (< $ (length gs)) ((gs $) 2) (length plain)))
  (seq [[k [from to]] :pairs (wrap-ranges gs (max 1 (- width (tui-width prefix))))]
    (def [b0 b1] [(at from) (at to)])
    (def p (if (zero? k) prefix rest))
    (def row-spans (seq [[s e st] :in spans :when (and (< s b1) (> e b0))]
                     [(+ (length p) (- (max s b0) b0)) (+ (length p) (- (min e b1) b0)) st]))
    (def row (string p (string/slice plain b0 b1)))
    (if (empty? row-spans) [style row] [style row row-spans])))

(def- heading-peg '(* (<- (between 1 6 "#")) (some " ") (<- (any 1))))
(def- list-peg '(* (<- (any " ")) (<- (+ (set "-*+") (* (between 1 3 :d) (set ".)")))) " " (<- (any 1))))

(defn- markdown-lines [text width]
  (def out @[])
  (var fenced false)
  (each line (string/split "\n" text)
    (cond
      (peg/match '(* (any " ") "```") line)
      (do (set fenced (not fenced)) (array/push out [(styles :info) (tui-truncate line width)]))
      fenced (each row (tui-wrap line width) (array/push out [(styles :code) row]))
      (if-let [[level heading] (peg/match heading-peg line)]
        (array/concat out (styled-rows heading width (if (= 1 (length level)) (styles :heading1) (styles :heading))))
        (if-let [[indent marker item] (peg/match list-peg line)]
          (let [bullet (string indent (if (index-of marker ["-" "*" "+"]) "•" marker) " ")]
            (array/concat out (styled-rows item width "" bullet (string/repeat " " (tui-width bullet)))))
          (array/concat out (styled-rows line width ""))))))
  out)

(defn- entry-lines [entry width expanded]
  (def text (tui-sanitize (string (entry :text))))
  (case (entry :kind)
    :user (seq [[k line] :pairs (tui-wrap text (- width 2))]
            [(styles :user) (string (if (zero? k) "› " "  ") line)])
    :text (markdown-lines text width)
    :thinking (map |[(styles :thinking) $] (tui-wrap text width))
    :tool (let [mark (case (entry :state) :running "…" :failed "✗" "✓")
                head (string "▸ " (tui-sanitize (string (entry :name))) " " mark)]
            [[(if (= :failed (entry :state)) (styles :failed) (styles :tool))
              (tui-truncate (if (empty? text) head (string head " " (first (string/split "\n" text)))) width)]
             # Expanded (Ctrl-T): the full result under the card.
             ;(if (and expanded (entry :full) (not (empty? (entry :full))))
                (map |[(styles :tool-body) (string "  │ " $)] (tui-wrap (tui-sanitize (entry :full)) (max 1 (- width 4))))
                [])])
    :error (map |[(styles :error) $] (tui-wrap (string "error: " text) width))
    :question (map |[(styles :question) $] (tui-wrap (string "? " text) width))
    (map |[(styles :info) $] (tui-wrap text width))))

# Wrapped lines are cached per entry while its text and width are unchanged.
(defn- cached-lines [entry width expanded]
  (def expanded (and expanded (= :tool (entry :kind))))
  (def key [width (length (entry :text)) (entry :state) expanded])
  (unless (= key (entry :cache-key))
    (put entry :cache-key key)
    (put entry :lines (entry-lines entry width expanded)))
  (entry :lines))

(defn- transcript-lines [state width]
  (def out @[])
  (var previous nil)
  (each entry (state :entries)
    (when (and previous (or (= :user (entry :kind)) (and (= :text (entry :kind)) (not= :text previous))))
      (array/push out ["" ""]))
    (array/concat out (cached-lines entry width (state :expanded)))
    (set previous (entry :kind)))
  out)

# Input rows (prompt marker, hard-wrapped) and the cursor's [row column].
(defn- input-layout [state width]
  (def s (state :input))
  (def avail (max 1 (- width 2)))
  (def rows @[@""])
  (var row 0)
  (var column 0)
  (var cursor nil)
  (each [g w offset] (glyphs s)
    (when (= offset (state :cursor)) (set cursor [row column]))
    (cond
      (= g "\n") (do (++ row) (set column 0) (array/push rows @""))
      (do
        (when (> (+ column w) avail) (++ row) (set column 0) (array/push rows @""))
        (buffer/push (rows row) g)
        (+= column w))))
  (when (and (nil? cursor) (>= column avail)) (++ row) (set column 0) (array/push rows @""))
  [(map string rows) (or cursor [row column])])

(defn- status-line [state width]
  (def u (state :usage))
  (def mode (cond (state :question) (if (asking? state) "question · Enter answers, Esc declines" "question · Enter answers")
                  (= :running (state :mode)) "running · Ctrl-C cancels"
                  (state :picker) "sessions"
                  "idle"))
  (def text (string " prime │ " (state :session) " │ " mode
                    (if (pos? (state :scroll)) (string " │ ↑" (state :scroll)) "")
                    " │ " (state :provider) "/" (state :model)
                    " │ tokens in " (u :input) " out " (u :output) " cache " (u :cache-read) "/" (u :cache-write)))
  (def shown (tui-truncate (tui-sanitize text) width))
  [(styles :status) (string shown (string/repeat " " (max 0 (- width (tui-width shown)))))])

(defn tui-render [state]
  (def [width height] (state :size))
  (def [input-rows [cursor-row cursor-column]] (input-layout state width))
  (def input-height (max 1 (min (length input-rows) (math/floor (/ height 3)))))
  (def first-input (max 0 (min (- (length input-rows) input-height) (- cursor-row (- input-height 1)))))
  (def body-height (max 0 (- height input-height 1)))
  (def body
    (if-let [picker (state :picker)]
      [["\e[1m" "Sessions — Enter switches, Esc closes"]
       ;(seq [[k name] :pairs (picker :items) :when (< k (- body-height 1))]
          [(if (= k (picker :index)) (styles :selected) "")
           (tui-truncate (string (if (= name (state :session)) "* " "  ") (tui-sanitize name)) width)])]
      (let [lines (transcript-lines state width)
            scroll (min (state :scroll) (max 0 (- (length lines) body-height)))
            end (- (length lines) scroll)]
        (put state :scroll scroll)
        (array/slice lines (max 0 (- end body-height)) end))))
  (def lines @[;body])
  (while (< (length lines) body-height) (array/push lines ["" ""]))
  (array/push lines (status-line state width))
  (for k first-input (+ first-input input-height)
    (array/push lines ["" (string (if (zero? k) "› " "  ") (get input-rows k ""))]))
  {:lines lines
   :cursor [(+ body-height 1 (- cursor-row first-input)) (+ 2 cursor-column)]})

(defn tui-frame [render]
  (def out @"\e[?2026h\e[?25l")
  (eachp [k [style text spans]] (render :lines)
    (buffer/push out (string/format "\e[%d;1H\e[2K" (+ k 1)) style)
    # Inline spans (markdown emphasis) are our own styles over sanitized text.
    (var at 0)
    (each [from to span-style] (or spans [])
      (buffer/push out (string/slice text at from) span-style (string/slice text from to) "\e[0m" style)
      (set at to))
    (buffer/push out (string/slice text at) (if (and (empty? style) (empty? (or spans []))) "" "\e[0m")))
  (def [row column] (render :cursor))
  (buffer/push out (string/format "\e[%d;%dH\e[?25h\e[?2026l" (+ row 1) (+ column 1)))
  out)

# --- The loop ---

# options: {:session :provider :model
#           :request (fn [request on-message]) one daemon request, messages as they arrive
#             (a question message carries :send, which answers on the turn's connection)
#           :prompt {:cwd :provider :model :access :web} the fields of prompt requests
#           :saved-sessions (fn [] names) sessions with durable history
#           :signals true: the daemon runs in this process, so during a turn Ctrl-C is a
#             signal (cells block the event loop) rather than a key}
# Keys are read while a turn runs: Ctrl-C sends a cancel request, Enter answers an open
# question, and other keys wait until the turn ends (typed ahead, as before).
# Without a terminal (tests, pipes) the same loop reads keys from stdin and draws to stdout.
(defn tui-run [options]
  (def terminal (native/terminal :raw))
  (def state (tui-state options))
  (def events (ev/chan 256))
  (def typeahead @[])
  (defn size []
    (or (native/terminal-size)
        [(or (scan-number (or (os/getenv "COLUMNS") "")) 80) (or (scan-number (or (os/getenv "LINES") "")) 24)]))
  (var drawn 0)
  (defn draw []
    (put state :size (size))
    (file/write stdout (tui-frame (tui-render state)))
    (file/flush stdout)
    (set drawn (os/clock :monotonic)))
  # A turn, or a /compact: a request whose messages arrive until its done.
  (defn start [request]
    (put state :mode :running)
    (when (and terminal (options :signals)) (native/terminal :signals))
    (ev/go (fn []
             (try ((options :request) request |(ev/give events [:message $]))
               ([err] (ev/give events [:message {:type "error" :error (string err)}])))
             (ev/give events [:turn-end]))))
  (defn turn [text]
    (tui-add state :user text)
    (start (merge (options :prompt) {:type "prompt" :session (state :session) :text text})))
  (defn compact [instructions]
    (tui-add state :info (string "/compact" (if (empty? instructions) "" (string " " instructions))))
    (start {:type "compact" :session (state :session) :instructions (unless (empty? instructions) instructions)}))
  (defn cancel []
    (tui-add state :info "[cancelling]")
    (def session (state :session))
    (ev/go (fn [] (try ((options :request) {:type "cancel" :session session} (fn [_] nil)) ([_] nil)))))
  (defn answer [text]
    (def question (state :question))
    (when-let [request (tui-answer state text)]
      (put state :question nil)
      ((question :send) request)))
  (defn decline []
    (def question (state :question))
    (put state :question nil)
    (tui-add state :user "answer: (declined)")
    ((question :send) {:type "answer" :id (question :id) :answer nil}))
  # The session's earlier transcript (durable history, or the daemon's open session).
  (defn history [name]
    (try ((options :request) {:type "history" :session name}
           |(when (and (= "history" ($ :type)) (= name (state :session))) (tui-history state $)))
      ([_] nil)))
  (defn switch [name]
    (unless (= name (state :session))
      (put (state :transcripts) (state :session) (state :entries))
      (put state :session name)
      (def kept ((state :transcripts) name))
      (put state :entries (or kept @[]))
      (unless kept (history name))
      (put state :scroll 0)
      (tui-add state :info (string "switched to session " name))))
  (defn sessions []
    (def names @{})
    (each name ((options :saved-sessions)) (put names name true))
    ((options :request) {:type "sessions"}
      (fn [m] (each s (or (m :sessions) []) (put names (s :name) true))))
    (put names (state :session) true)
    (def items (sort (keys names)))
    (put state :picker @{:items items :index (or (index-of (state :session) items) 0)}))
  (var running true)
  (var eof false)
  (defn key [k]
    (cond
      (= k :toggle-tools) (tui-key state k)
      (and (= :running (state :mode)) (= k :ctrl-c)) (cancel)
      (and (= :running (state :mode)) (not (state :question))) (unless (state :locked) (array/push typeahead k))
      (match (tui-key state k)
        [:exit] (set running false)
        [:submit text] (if (state :question) (answer text) (turn text))
        [:decline] (when (state :question) (decline))
        [:sessions] (sessions)
        [:compact instructions] (compact instructions)
        [:switch name] (switch name)
        _ nil)))
  # Keys typed during a turn, once it ends (until one starts the next turn).
  (defn drain []
    (while (and running (= :idle (state :mode)) (not (empty? typeahead)))
      (def k (first typeahead))
      (array/remove typeahead 0)
      (key k))
    (when (and eof (= :idle (state :mode)) (empty? typeahead)) (set running false)))
  (def reader
    (ev/go (fn []
             (forever
               (def input (native/terminal-read 0))
               (if (= :timeout input)
                 (native/terminal-wait)
                 (do (ev/give events [:input input]) (when (nil? input) (break))))))))
  (defer (do (try (ev/cancel reader "exit") ([_] nil)) (native/terminal :restore))
    (history (state :session))
    (tui-add state :info (string "Prime — session " (state :session)
                                 ". Enter sends, Ctrl-J adds a line, Ctrl-O lists sessions, Ctrl-T expands tool results, Ctrl-C cancels a turn or exits."))
    (var pending "")
    (var redraw false)
    (draw)
    (while running
      (match (ev/take events)
        [:input nil] (do (set eof true) (drain))
        [:input :resize] (draw)
        [:input bytes]
        (let [[keys rest] (tui-keys pending bytes)]
          (set pending rest)
          (each k keys (when running (key k)))
          (draw))
        [:message message]
        (do
          (tui-message state message)
          # In-process, Ctrl-C is a signal during a turn; while a question is open it is a
          # key again, so it cancels through the daemon (settling the question cancelled).
          (when (and terminal (options :signals) (= :running (state :mode)))
            (case (message :type)
              "question" (native/terminal :raw)
              "question-closed" (native/terminal :signals)))
          # Streamed deltas are drawn at most every 30 ms (a skipped one soon after);
          # everything else at once.
          (cond
            (or (not (index-of (message :type) ["text" "thinking"]))
                (> (- (os/clock :monotonic) drawn) 0.03))
            (draw)
            (not redraw)
            (do (set redraw true) (ev/spawn (ev/sleep 0.03) (ev/give events [:redraw])))))
        [:redraw] (do (set redraw false) (draw))
        [:turn-end]
        (do
          (put state :mode :idle)
          (put state :question nil)
          (put state :locked nil)
          (when (and terminal (options :signals)) (native/terminal :raw))
          (draw)
          (drain)
          (draw)))))
  0)
